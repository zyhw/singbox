#!/bin/bash
set -euo pipefail

# 定义颜色
CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

REPO_RAW="https://raw.githubusercontent.com/zyhw/singbox/refs/heads/main/sing.sh"
CONFIG_FILE="/etc/sing-box/config.json"
NODE_META_FILE="/etc/sing-box/node.conf"
MANAGE_SCRIPT="/usr/local/bin/sing-box-manage.sh"
SB_BIN="/usr/local/bin/sb"
SYSCTL_FILE="/etc/sysctl.d/99-sing-box-optimize.conf"
LIMITS_FILE="/etc/security/limits.d/99-sing-box.conf"
SYSTEMD_DROPIN_DIR="/etc/systemd/system/sing-box.service.d"
SYSTEMD_LIMITS_FILE="${SYSTEMD_DROPIN_DIR}/limits.conf"

SUDO=""

die() {
    echo -e "${RED}错误: $*${NC}" >&2
    exit 1
}

init_sudo() {
    if [ "${EUID:-$(id -u)}" -eq 0 ]; then
        SUDO=""
    else
        command -v sudo >/dev/null 2>&1 || die "需要 root 权限或 sudo。"
        SUDO="sudo"
    fi
}

is_container() {
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        local virt
        virt=$(systemd-detect-virt --container || echo "none")
        if [ "$virt" != "none" ]; then
            return 0
        fi
    fi
    if [ -f /.dockerenv ] || grep -q 'docker\|lxc' /proc/1/cgroup 2>/dev/null; then
        return 0
    fi
    return 1
}

is_valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "[:.]${port}$"
    else
        return 1
    fi
}

find_next_free_port() {
    local port="$1"
    local exclude_port="${2:-}"
    local p="$port"
    while [ "$p" -le 65535 ]; do
        if [ "$p" != "$exclude_port" ] && ! is_port_in_use "$p"; then
            echo "$p"
            return 0
        fi
        p=$((p + 1))
    done
    p=1024
    while [ "$p" -lt "$port" ]; do
        if [ "$p" != "$exclude_port" ] && ! is_port_in_use "$p"; then
            echo "$p"
            return 0
        fi
        p=$((p + 1))
    done
    return 1
}

fetch_url() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -4fsSL --connect-timeout 5 --max-time 10 "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -4qO- --timeout=10 "$url" 2>/dev/null
    else
        return 1
    fi
}

fetch_url6() {
    local url="$1"
    if command -v curl >/dev/null 2>&1; then
        curl -6fsSL --connect-timeout 5 --max-time 8 "$url" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -6qO- --timeout=8 "$url" 2>/dev/null
    else
        return 1
    fi
}

urlencode() {
    local s="$1"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$s"
    else
        local encoded="" c o i len
        local LC_ALL=C
        len=${#s}
        for ((i = 0; i < len; i++)); do
            c="${s:i:1}"
            case "$c" in
                [a-zA-Z0-9.~_-]) o="$c" ;;
                *) printf -v o '%%%02X' "'$c" ;;
            esac
            encoded+="$o"
        done
        printf '%s' "$encoded"
    fi
}

json_quote() {
    local s="$1"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import json, sys; print(json.dumps(sys.argv[1], ensure_ascii=False))' "$s"
    else
        s="${s//\\/\\\\}"
        s="${s//\"/\\\"}"
        printf '"%s"' "$s"
    fi
}

normalize_sni() {
    local s="$1"
    s="$(printf '%s' "$s" | tr -d '[:space:]')"
    s="${s#*://}"
    s="${s%%/*}"
    s="${s%%:*}"
    s="$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]')"
    printf '%s' "$s"
}

get_public_ip() {
    local ip="" url
    for url in \
        "https://api.ipify.org" \
        "https://ifconfig.me/ip" \
        "https://ipinfo.io/ip"; do
        ip="$(fetch_url "$url" | tr -d '\r\n' | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -n1 || true)"
        [ -n "$ip" ] && break
    done
    if [ -z "$ip" ]; then
        ip="$(ip route get 1.1.1.1 2>/dev/null | awk '/src/ {for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)"
        if [ -z "$ip" ]; then
            ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
        fi
        if [ -n "$ip" ]; then
            echo -e "${YELLOW}警告: 外部 IP 接口均不可达，已回退至本机网卡地址 (${ip})，若为 NAT/云内网环境请手动替换分享链接中的 IP。${NC}" >&2
        fi
    fi
    printf '%s' "$ip"
}

get_public_ip6() {
    local ip6="" url
    if ! ip -6 route show 2>/dev/null | grep -q "default"; then
        return 0
    fi
    for url in \
        "https://api6.ipify.org" \
        "https://ifconfig.me/ip"; do
        ip6="$(fetch_url6 "$url" | tr -d '\r\n[:space:]' | grep -Eo '^[0-9a-fA-F:]+$' | grep ':' | head -n1 || true)"
        [ -n "$ip6" ] && break
    done
    printf '%s' "$ip6"
}

get_country_code() {
    local ip="$1"
    local cc=""

    cc="$(fetch_url "https://ipinfo.io/${ip}/json" | sed -nE 's/.*"country"[[:space:]]*:[[:space:]]*"([A-Za-z]{2})".*/\1/p' | head -n1 || true)"
    if [ -z "$cc" ]; then
        cc="$(fetch_url "https://ipapi.co/${ip}/json/" | sed -nE 's/.*"country_code"[[:space:]]*:[[:space:]]*"([A-Za-z]{2})".*/\1/p' | head -n1 || true)"
    fi
    if [ -z "$cc" ]; then
        cc="$(fetch_url "https://ipwho.is/${ip}" | sed -nE 's/.*"country_code"[[:space:]]*:[[:space:]]*"([A-Za-z]{2})".*/\1/p' | head -n1 || true)"
    fi

    printf '%s' "$(printf '%s' "$cc" | tr '[:lower:]' '[:upper:]')"
}

get_sni_candidates() {
    case "$1" in
        US)
            echo "computerhistory.org www.exploratorium.edu www.cmog.org www.thehenryford.org www.montereybayaquarium.org"
            ;;
        GB)
            echo "www.railwaymuseum.org.uk www.scienceandmediamuseum.org.uk www.rmg.co.uk www.nationaltrust.org.uk"
            ;;
        DE)
            echo "www.technik-museum.de www.phaeno.de www.dasa-dortmund.de www.senckenberg.de"
            ;;
        JP)
            echo "www.kobe-oukoku.com kyotomm.jp www.tepia.jp www.kaiyukan.com www.ghibli-museum.jp"
            ;;
        KR)
            echo "www.sciencecenter.go.kr www.samsung.com"
            ;;
        FR)
            echo "www.cite-espace.com www.musee-marine.fr museedesconfluences.fr"
            ;;
        SG)
            echo "www.science.edu.sg www.nationalgallery.sg www.gardensbythebay.com.sg"
            ;;
        MY)
            echo "iamm.org.my www.royalselangor.com www.gamudaland.com.my"
            ;;
        TW)
            echo "beitoumuseum.org.tw www.huashan1914.com www.opentix.life www.nmtl.gov.tw www.ntm.gov.tw"
            ;;
        HK)
            echo "www.kfbg.org hk.science.museum www.hkmemory.hk www.mplus.org.hk"
            ;;
        *)
            echo "www.cloudflare.com speed.cloudflare.com www.samsung.com www.nvidia.com www.amd.com"
            ;;
    esac
}

measure_latency() {
    local domain="$1"
    local out ms
    out="$(curl -4s --connect-timeout 2 --max-time 4 -o /dev/null -w '%{time_connect}' "https://${domain}/" 2>/dev/null || true)"
    ms="$(printf '%s' "$out" | awk '{printf "%.0f", $1 * 1000}' 2>/dev/null || true)"
    if [[ "$ms" =~ ^[0-9]+$ ]] && [ "$ms" -gt 0 ]; then
        printf '%s' "$ms"
    fi
}

check_sni_tls13() {
    local domain="$1"
    timeout 4 openssl s_client -connect "${domain}:443" -servername "${domain}" -tls1_3 </dev/null 2>/dev/null | grep -q "TLSv1.3"
}

select_default_sni() {
    local cc="$1"
    local candidates domain ms results="" sorted_domains=""
    candidates="$(get_sni_candidates "$cc")"

    for domain in $candidates; do
        domain="$(normalize_sni "$domain")"
        ms="$(measure_latency "$domain")"
        if [ -n "$ms" ]; then
            results+="${ms} ${domain}"$'\n'
        fi
    done

    if [ -n "$results" ]; then
        sorted_domains="$(printf '%s' "$results" | sort -n | awk '{print $2}')"
        for domain in $sorted_domains; do
            if check_sni_tls13 "$domain"; then
                printf '%s' "$domain"
                return 0
            fi
        done
    fi

    # 地区候选未命中时回退至全局稳定域名并校验 TLS 1.3
    for domain in www.cloudflare.com www.samsung.com www.nvidia.com www.amd.com; do
        if check_sni_tls13 "$domain"; then
            printf '%s' "$domain"
            return 0
        fi
    done

    printf '%s' "www.cloudflare.com"
}

cleanup_old_firewall_rules() {
    local port="$1"
    [ -z "$port" ] && return 0

    # 1. UFW 清理
    if command -v ufw >/dev/null 2>&1 && $SUDO ufw status | grep -q "Status: active"; then
        $SUDO ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
    fi

    # 2. Firewalld 清理
    if command -v firewall-cmd >/dev/null 2>&1 && $SUDO firewall-cmd --state >/dev/null 2>&1; then
        $SUDO firewall-cmd --zone=public --remove-port="${port}/tcp" --permanent >/dev/null 2>&1 || true
        $SUDO firewall-cmd --reload >/dev/null 2>&1 || true
    fi

    # 3. Iptables/Ip6tables 清理
    local iptables_changed=0
    if command -v iptables >/dev/null 2>&1; then
        while $SUDO iptables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; do
            $SUDO iptables -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || break
        done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        while $SUDO ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1; do
            $SUDO ip6tables -D INPUT -p tcp --dport "$port" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || break
        done
    fi
    if [ "$iptables_changed" -eq 1 ]; then
        if command -v netfilter-persistent >/dev/null 2>&1; then
            $SUDO netfilter-persistent save >/dev/null 2>&1 || true
        elif command -v service >/dev/null 2>&1 && $SUDO service iptables-persistent status >/dev/null 2>&1; then
            $SUDO service iptables-persistent save >/dev/null 2>&1 || true
        elif command -v systemctl >/dev/null 2>&1 && $SUDO systemctl is-active iptables >/dev/null 2>&1; then
            $SUDO service iptables save >/dev/null 2>&1 || true
        fi
    fi

    # 4. 1Panel 清理
    if [ -f "/opt/1panel/db/agent.db" ] && [ -d "/opt/1panel/firewall" ]; then
        local rules_file="/opt/1panel/firewall/1panel_basic.rules"
        if [ -f "$rules_file" ]; then
            $SUDO sed -i "/dport ${port} /d" "$rules_file" 2>/dev/null || true
        fi
        local db_file="/opt/1panel/db/agent.db"
        $SUDO python3 -c "
import sqlite3
try:
    conn = sqlite3.connect('$db_file')
    cursor = conn.cursor()
    cursor.execute(\"DELETE FROM firewalls WHERE port='${port}'\")
    conn.commit()
    conn.close()
except Exception:
    pass
" >/dev/null 2>&1 || true
        $SUDO systemctl restart 1panel-core >/dev/null 2>&1 || true
    fi
}

show_firewall_summary() {
    echo -e "\n${CYAN}================ 防火墙端口放行概览 ==================${NC}"
    local fw_active="无活动防火墙"

    if command -v ufw >/dev/null 2>&1 && $SUDO ufw status | grep -q "Status: active"; then
        fw_active="UFW (已启用)"
        echo -e "系统防火墙: ${fw_active}"
        echo -e "当前放行的 sing-box 端口规则:"
        local pattern=""
        if [ -n "${VLESS_PORT:-}" ]; then
            pattern="${VLESS_PORT}"
        fi
        if [ -n "${SOCKS_PORT:-}" ]; then
            if [ -n "$pattern" ]; then
                pattern="${pattern}|${SOCKS_PORT}"
            else
                pattern="${SOCKS_PORT}"
            fi
        fi
        if [ -n "$pattern" ]; then
            $SUDO ufw status numbered | grep -E "(^|[[:space:]])(${pattern})(/tcp|[[:space:]]|$)" || echo "  未在 UFW 中找到对应规则"
        else
            echo "  未配置端口规则"
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && $SUDO firewall-cmd --state >/dev/null 2>&1; then
        fw_active="Firewalld (已启用)"
        echo -e "系统防火墙: ${fw_active}"
        echo -e "当前开放的全部端口:"
        local ports
        ports=$($SUDO firewall-cmd --zone=public --list-ports 2>/dev/null || echo "")
        echo -e "  已开放端口: ${ports:-无}"
    elif command -v iptables >/dev/null 2>&1; then
        fw_active="Iptables"
        echo -e "系统防火墙: ${fw_active}"
        echo -e "当前放行的 sing-box 端口规则:"
        local pattern=""
        if [ -n "${VLESS_PORT:-}" ]; then
            pattern="${VLESS_PORT}"
        fi
        if [ -n "${SOCKS_PORT:-}" ]; then
            if [ -n "$pattern" ]; then
                pattern="${pattern}|${SOCKS_PORT}"
            else
                pattern="${SOCKS_PORT}"
            fi
        fi
        if [ -n "$pattern" ]; then
            $SUDO iptables -L INPUT -n --line-numbers | grep -E "dpt:(${pattern})([[:space:]]|$)" || echo "  未在 Iptables 中找到对应规则"
        else
            echo "  未配置端口规则"
        fi
    else
        echo -e "系统防火墙: ${fw_active}"
    fi

    if [ -f "/opt/1panel/db/agent.db" ]; then
        echo -e "1Panel 防火墙状态: 已同步配置"
    fi
    echo -e "${CYAN}==================================================${NC}"
}

get_latest_apt_114_version() {
    apt-cache madison sing-box 2>/dev/null \
        | awk '{print $3}' \
        | grep -E '^1\.14\.[0-9]+([-+~].*)?$' \
        | sort -V \
        | tail -n 1
}

install_sing_box_apt_114() {
    local ver
    ver="$(get_latest_apt_114_version)"
    if [ -n "$ver" ]; then
        $SUDO apt-mark unhold sing-box sing-box-beta >/dev/null 2>&1 || true
        if ! $SUDO apt-get install -yq --allow-downgrades --allow-change-held-packages "sing-box=$ver"; then
            $SUDO apt-mark unhold sing-box sing-box-beta >/dev/null 2>&1 || true
            $SUDO apt-get install -yq --allow-downgrades --allow-change-held-packages "sing-box=$ver"
        fi
    else
        die "apt 源中未找到 sing-box 1.14.x 版本。"
    fi
}

get_latest_github_114_version() {
    local tmp_file
    tmp_file="$(mktemp)"
    if curl -fsSL --connect-timeout 5 --max-time 20 \
        "https://api.github.com/repos/SagerNet/sing-box/releases?per_page=100" \
        -o "$tmp_file"; then
        jq -r '.[].tag_name' "$tmp_file" 2>/dev/null \
            | sed -n 's/^v\(1\.14\.[0-9]\+\)$/\1/p' \
            | sort -V \
            | tail -n 1
    fi
    rm -f "$tmp_file"
}

save_node_meta() {
    local tmp_meta
    tmp_meta="$(mktemp)"
    {
        printf 'SERVER_IP=%q\n' "${SERVER_IP:-}"
        printf 'SERVER_IP6=%q\n' "${SERVER_IP6:-}"
        printf 'NODE_NAME=%q\n' "${NODE_NAME:-}"
        printf 'SNI=%q\n' "${SNI:-}"
        printf 'VLESS_PORT=%q\n' "${VLESS_PORT:-}"
        printf 'UUID=%q\n' "${UUID:-}"
        printf 'PUBLIC_KEY=%q\n' "${PUBLIC_KEY:-}"
        printf 'SHORT_ID=%q\n' "${SHORT_ID:-}"
        printf 'PROTO_CHOICE=%q\n' "${PROTO_CHOICE:-1}"
        printf 'SOCKS_PORT=%q\n' "${SOCKS_PORT:-}"
        printf 'SOCKS_USER=%q\n' "${SOCKS_USER:-}"
        printf 'SOCKS_PASS=%q\n' "${SOCKS_PASS:-}"
    } > "$tmp_meta"
    $SUDO install -m 600 "$tmp_meta" "$NODE_META_FILE"
    rm -f "$tmp_meta"
}

build_share_links() {
    local name_v4="${NODE_NAME:-Auto_Reality}"
    local name_v6="${name_v4}_IPv6"
    local enc_v4 enc_v6 name_v4_q name_v6_q

    enc_v4="$(urlencode "$name_v4")"
    enc_v6="$(urlencode "$name_v6")"
    name_v4_q="$(json_quote "$name_v4")"
    name_v6_q="$(json_quote "$name_v6")"

    VLESS_LINK="vless://${UUID}@${SERVER_IP}:${VLESS_PORT}?type=tcp&encryption=none&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${SNI}&sid=${SHORT_ID}&flow=xtls-rprx-vision#${enc_v4}"
    CLASH_LINK="- {name: ${name_v4_q}, type: vless, server: \"${SERVER_IP}\", port: ${VLESS_PORT}, uuid: \"${UUID}\", network: tcp, tls: true, udp: true, servername: \"${SNI}\", flow: xtls-rprx-vision, client-fingerprint: chrome, reality-opts: {public-key: \"${PUBLIC_KEY}\", short-id: \"${SHORT_ID}\"}}"

    VLESS_LINK6=""
    CLASH_LINK6=""
    if [ -n "${SERVER_IP6:-}" ]; then
        VLESS_LINK6="vless://${UUID}@[${SERVER_IP6}]:${VLESS_PORT}?type=tcp&encryption=none&security=reality&pbk=${PUBLIC_KEY}&fp=chrome&sni=${SNI}&sid=${SHORT_ID}&flow=xtls-rprx-vision#${enc_v6}"
        CLASH_LINK6="- {name: ${name_v6_q}, type: vless, server: \"${SERVER_IP6}\", port: ${VLESS_PORT}, uuid: \"${UUID}\", network: tcp, tls: true, udp: true, servername: \"${SNI}\", flow: xtls-rprx-vision, client-fingerprint: chrome, reality-opts: {public-key: \"${PUBLIC_KEY}\", short-id: \"${SHORT_ID}\"}}"
    fi

    SOCKS_LINK=""
    SOCKS_LINK6=""
    if [ "${PROTO_CHOICE:-1}" != "2" ] && [ -n "${SOCKS_PORT:-}" ]; then
        SOCKS_LINK="socks5://${SOCKS_USER}:${SOCKS_PASS}@${SERVER_IP}:${SOCKS_PORT}"
        if [ -n "${SERVER_IP6:-}" ]; then
            SOCKS_LINK6="socks5://${SOCKS_USER}:${SOCKS_PASS}@[${SERVER_IP6}]:${SOCKS_PORT}"
        fi
    fi
}

print_node_info() {
    echo -e "\n${CYAN}==================================================${NC}"
    echo -e "  节点名称: ${NODE_NAME}"
    echo -e "  服务器地址: ${SERVER_IP}:${VLESS_PORT}"
    if [ -n "${SERVER_IP6:-}" ]; then
        echo -e "  IPv6 地址: [${SERVER_IP6}]:${VLESS_PORT}"
    fi
    echo -e "  SNI: ${SNI}"
    echo -e "  UUID: ${UUID}"
    echo -e "  Public Key: ${PUBLIC_KEY}"
    echo -e "  Short ID: ${SHORT_ID}"
    echo -e "${CYAN}==================================================${NC}"
    echo -e "${CYAN}【VLESS Reality - IPv4】${NC}"
    echo -e "${VLESS_LINK}"
    echo -e "\n${CYAN}【Clash / Mihomo 节点 - IPv4】${NC}"
    echo -e "${CLASH_LINK}"

    if [ -n "${VLESS_LINK6:-}" ]; then
        echo -e "\n${CYAN}【VLESS Reality - IPv6】${NC}"
        echo -e "${VLESS_LINK6}"
        echo -e "\n${CYAN}【Clash / Mihomo 节点 - IPv6】${NC}"
        echo -e "${CLASH_LINK6}"
    fi

    if [ -n "${SOCKS_LINK:-}" ]; then
        echo -e "\n${CYAN}【SOCKS5 代理 - IPv4】${NC}"
        echo -e "${SOCKS_LINK}"
        if [ -n "${SOCKS_LINK6:-}" ]; then
            echo -e "\n${CYAN}【SOCKS5 代理 - IPv6】${NC}"
            echo -e "${SOCKS_LINK6}"
        fi
    fi

    if command -v qrencode >/dev/null 2>&1; then
        echo -e "\n${CYAN}【VLESS IPv4 二维码】${NC}"
        qrencode -t ANSIUTF8 -m 1 "${VLESS_LINK}" 2>/dev/null || true
    fi
    echo -e "${CYAN}==================================================${NC}"
}

install_self() {
    local self=""
    self="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
    if [ -f "$self" ] && [ -s "$self" ]; then
        $SUDO install -m 0755 "$self" "$MANAGE_SCRIPT"
    else
        local tmp_self
        tmp_self="$(mktemp)"
        if fetch_url "$REPO_RAW" > "$tmp_self" && [ -s "$tmp_self" ]; then
            $SUDO install -m 0755 "$tmp_self" "$MANAGE_SCRIPT"
            rm -f "$tmp_self"
        else
            rm -f "$tmp_self"
            echo -e "${YELLOW}警告: 无法获取脚本副本，已跳过 sb 快捷管理命令安装。${NC}"
            return 0
        fi
    fi
    $SUDO ln -sf "$MANAGE_SCRIPT" "$SB_BIN"
    echo -e "${GREEN}✓ 快捷管理命令 sb 已安装（输入 sb 打开菜单，或 sb info 查看链接）。${NC}"
}

show_info() {
    init_sudo
    if ! $SUDO test -f "$NODE_META_FILE"; then
        echo -e "${RED}未找到节点元信息 (${NODE_META_FILE})，请先执行部署脚本。${NC}" >&2
        return 1
    fi
    # shellcheck disable=SC1090
    source <($SUDO cat "$NODE_META_FILE")
    build_share_links
    print_node_info
}

show_status() {
    init_sudo
    local ver
    ver="$(sing-box version 2>/dev/null | head -n1 || echo "未安装")"
    echo -e "${CYAN}sing-box 版本: ${ver}${NC}"
    $SUDO systemctl status sing-box --no-pager || true
}

restart_service() {
    init_sudo
    if ! $SUDO test -f "$CONFIG_FILE"; then
        die "未找到配置文件: ${CONFIG_FILE}"
    fi
    if $SUDO sing-box check -c "$CONFIG_FILE"; then
        $SUDO systemctl restart sing-box
        echo -e "${GREEN}✓ sing-box 配置校验通过，服务已重启。${NC}"
    else
        die "配置校验失败，服务未重启。"
    fi
}

uninstall_sing_box() {
    init_sudo
    read -rp "确认彻底卸载 sing-box、配置、优化参数、防火墙规则及 sb 管理命令吗？[y/N]: " confirm
    if [[ ! "${confirm:-}" =~ ^[Yy]$ ]]; then
        echo "已取消卸载。"
        return 0
    fi

    local port_vless="" port_socks=""
    if $SUDO test -f "$NODE_META_FILE"; then
        # shellcheck disable=SC1090
        source <($SUDO cat "$NODE_META_FILE")
        port_vless="${VLESS_PORT:-}"
        port_socks="${SOCKS_PORT:-}"
    elif $SUDO test -f "$CONFIG_FILE" && command -v jq >/dev/null 2>&1; then
        port_vless="$($SUDO jq -r '.inbounds[] | select(.type=="vless") | .listen_port' "$CONFIG_FILE" 2>/dev/null | head -n 1 || true)"
        port_socks="$($SUDO jq -r '.inbounds[] | select(.type=="socks") | .listen_port' "$CONFIG_FILE" 2>/dev/null | head -n 1 || true)"
    fi

    echo -e "${YELLOW}正在停止并卸载 sing-box...${NC}"
    $SUDO systemctl stop sing-box >/dev/null 2>&1 || true
    $SUDO systemctl disable sing-box >/dev/null 2>&1 || true

    if [[ "$port_vless" =~ ^[0-9]+$ ]]; then
        echo "正在清理 VLESS 防火墙规则 (端口: ${port_vless})..."
        cleanup_old_firewall_rules "$port_vless"
    fi
    if [[ "$port_socks" =~ ^[0-9]+$ ]]; then
        echo "正在清理 SOCKS5 防火墙规则 (端口: ${port_socks})..."
        cleanup_old_firewall_rules "$port_socks"
    fi

    if command -v apt-get >/dev/null 2>&1; then
        $SUDO apt-mark unhold sing-box sing-box-beta >/dev/null 2>&1 || true
        $SUDO apt-get remove --purge -y sing-box sing-box-beta >/dev/null 2>&1 || true
        $SUDO apt-get autoremove -y >/dev/null 2>&1 || true
    fi

    $SUDO rm -rf /etc/sing-box /var/lib/sing-box
    $SUDO rm -f "${SYSCTL_FILE}" "${LIMITS_FILE}" "${SYSTEMD_LIMITS_FILE}"
    $SUDO rmdir "${SYSTEMD_DROPIN_DIR}" 2>/dev/null || true
    $SUDO rm -f "${MANAGE_SCRIPT}" "${SB_BIN}"

    $SUDO sysctl --system >/dev/null 2>&1 || true
    $SUDO systemctl daemon-reload >/dev/null 2>&1 || true
    echo -e "${GREEN}✓ sing-box、配置、优化 drop-in 及 sb 命令已彻底卸载。${NC}"
}

show_menu() {
    init_sudo
    while true; do
        echo
        echo -e "${CYAN}======================================${NC}"
        echo -e "${CYAN}         sing-box 快捷管理菜单        ${NC}"
        echo -e "${CYAN}======================================${NC}"
        echo " 1) 查看节点信息 / 链接 / Clash / 二维码"
        echo " 2) 查看服务状态与版本"
        echo " 3) 校验配置并重启服务"
        echo " 4) 重新部署 / 修改配置"
        echo " 5) 彻底卸载（含配置、优化与防火墙规则）"
        echo " 0) 退出"
        echo -e "${CYAN}======================================${NC}"
        read -rp "请输入选项 [0-5]: " choice
        case "${choice:-}" in
            1) show_info || true ;;
            2) show_status || true ;;
            3) restart_service || true ;;
            4) do_install ;;
            5)
                uninstall_sing_box
                exit 0
                ;;
            0) exit 0 ;;
            *) echo -e "${YELLOW}无效选项，请重新输入。${NC}" ;;
        esac
    done
}

do_install() {
    init_sudo

    # 检测旧配置文件并提取原有端口
    local OLD_VLESS_PORT="" OLD_SOCKS_PORT=""
    if $SUDO test -f "$CONFIG_FILE"; then
        if ! command -v jq >/dev/null 2>&1; then
            if command -v apt-get >/dev/null 2>&1; then
                $SUDO apt-get update -qq && $SUDO apt-get install -y jq >/dev/null 2>&1 || true
            fi
        fi
        if command -v jq >/dev/null 2>&1; then
            OLD_VLESS_PORT=$($SUDO jq -r '.inbounds[] | select(.type=="vless") | .listen_port' "$CONFIG_FILE" 2>/dev/null | head -n 1 || true)
            OLD_SOCKS_PORT=$($SUDO jq -r '.inbounds[] | select(.type=="socks") | .listen_port' "$CONFIG_FILE" 2>/dev/null | head -n 1 || true)

            if ! [[ "$OLD_VLESS_PORT" =~ ^[0-9]+$ ]]; then
                OLD_VLESS_PORT=""
            fi
            if ! [[ "$OLD_SOCKS_PORT" =~ ^[0-9]+$ ]]; then
                OLD_SOCKS_PORT=""
            fi
        fi

        if $SUDO systemctl is-active sing-box >/dev/null 2>&1; then
            echo -e "${YELLOW}检测到原有 sing-box 服务正在运行，正在停止以释放端口...${NC}"
            $SUDO systemctl stop sing-box &>/dev/null || true
        fi
    fi

    SOCKS_PORT=""
    SOCKS_USER=""
    SOCKS_PASS=""
    SOCKS_LINK=""
    SOCKS_LINK6=""
    VLESS_LINK=""
    VLESS_LINK6=""
    CLASH_LINK=""
    CLASH_LINK6=""

    echo -e "${CYAN}正在开始 sing-box 全自动部署...${NC}"

    # 协议模式选择
    echo -e "\n请选择协议模式:"
    echo "1. VLESS + SOCKS5（默认）"
    echo "2. 仅 VLESS"
    read -rp "请输入选项 [默认: 1]: " PROTO_CHOICE
    PROTO_CHOICE=${PROTO_CHOICE:-1}
    if [ "$PROTO_CHOICE" != "1" ] && [ "$PROTO_CHOICE" != "2" ]; then
        echo -e "${YELLOW}无效选项，已回退到默认模式: 1${NC}"
        PROTO_CHOICE=1
    fi

    # 端口配置
    local PORT_CONFIGURED=0 PORT_OPT OFFSET ORIG_VLESS_PORT ORIG_SOCKS_PORT
    if [ -n "$OLD_VLESS_PORT" ]; then
        echo -e "\n检测到原有 sing-box 端口配置:"
        echo -e "  - VLESS 端口: ${OLD_VLESS_PORT}"
        if [ -n "$OLD_SOCKS_PORT" ]; then
            echo -e "  - SOCKS5 端口: ${OLD_SOCKS_PORT}"
        fi
        echo "请选择端口配置方式:"
        echo "1. 沿用原有端口 (默认)"
        echo "2. 在原有端口基础上更改一个随机数字 (添加 1-100 的随机偏移) 生成当前安装端口"
        echo "3. 手动输入端口配置"
        read -rp "请输入选项 [1-3, 默认: 1]: " PORT_OPT
        PORT_OPT=${PORT_OPT:-1}

        if [ "$PORT_OPT" == "1" ]; then
            VLESS_PORT="$OLD_VLESS_PORT"
            if [ -n "$OLD_SOCKS_PORT" ]; then
                SOCKS_PORT="$OLD_SOCKS_PORT"
            fi
            PORT_CONFIGURED=1
            echo -e "${GREEN}已选择沿用原有端口。${NC}"
        elif [ "$PORT_OPT" == "2" ]; then
            OFFSET=$((RANDOM % 100 + 1))
            if [ $((OLD_VLESS_PORT + OFFSET)) -le 65535 ]; then
                VLESS_PORT=$((OLD_VLESS_PORT + OFFSET))
            else
                VLESS_PORT=$((OLD_VLESS_PORT - OFFSET))
            fi

            if [ -n "$OLD_SOCKS_PORT" ]; then
                if [ $((OLD_SOCKS_PORT + OFFSET)) -le 65535 ]; then
                    SOCKS_PORT=$((OLD_SOCKS_PORT + OFFSET))
                else
                    SOCKS_PORT=$((OLD_SOCKS_PORT - OFFSET))
                fi
                if [ "$SOCKS_PORT" -eq "$VLESS_PORT" ]; then
                    if [ "$SOCKS_PORT" -lt 65535 ]; then
                        SOCKS_PORT=$((SOCKS_PORT + 1))
                    else
                        SOCKS_PORT=$((SOCKS_PORT - 1))
                    fi
                fi
            fi
            PORT_CONFIGURED=1
            echo -e "${GREEN}已根据原有端口添加随机偏移 (+${OFFSET} 或 -${OFFSET}) 生成当前端口:${NC}"
            echo -e "  - VLESS 端口: ${VLESS_PORT}"
            if [ -n "$OLD_SOCKS_PORT" ]; then
                echo -e "  - SOCKS5 端口: ${SOCKS_PORT}"
            fi
        fi
    fi

    if [ "$PORT_CONFIGURED" -ne 1 ]; then
        while true; do
            read -rp "请输入 VLESS 端口 [默认: 443]: " VLESS_PORT
            VLESS_PORT=${VLESS_PORT:-443}
            if is_valid_port "$VLESS_PORT"; then
                break
            fi
            echo -e "${YELLOW}VLESS 端口无效，请输入 1-65535 之间的数字。${NC}"
        done
        ORIG_VLESS_PORT="$VLESS_PORT"
        VLESS_PORT="$(find_next_free_port "$VLESS_PORT")" || die "未找到可用的 VLESS 端口。"
        if [ "$VLESS_PORT" != "$ORIG_VLESS_PORT" ]; then
            echo -e "${YELLOW}VLESS 端口 ${ORIG_VLESS_PORT} 已被占用，自动调整为 ${VLESS_PORT}${NC}"
        fi
        if [ "$PROTO_CHOICE" != "2" ]; then
            while true; do
                read -rp "请输入 SOCKS5 端口 [默认: 1080]: " SOCKS_PORT
                SOCKS_PORT=${SOCKS_PORT:-1080}
                if is_valid_port "$SOCKS_PORT"; then
                    break
                fi
                echo -e "${YELLOW}SOCKS5 端口无效，请输入 1-65535 之间的数字。${NC}"
            done
            ORIG_SOCKS_PORT="$SOCKS_PORT"
            SOCKS_PORT="$(find_next_free_port "$SOCKS_PORT" "$VLESS_PORT")" || die "未找到可用的 SOCKS5 端口。"
            if [ "$SOCKS_PORT" != "$ORIG_SOCKS_PORT" ]; then
                echo -e "${YELLOW}SOCKS5 端口 ${ORIG_SOCKS_PORT} 已冲突或被占用，自动调整为 ${SOCKS_PORT}${NC}"
            fi
        fi
    else
        is_valid_port "$VLESS_PORT" || die "生成的 VLESS 端口无效: $VLESS_PORT"
        ORIG_VLESS_PORT="$VLESS_PORT"
        VLESS_PORT="$(find_next_free_port "$VLESS_PORT")" || die "未找到可用的 VLESS 端口。"
        if [ "$VLESS_PORT" != "$ORIG_VLESS_PORT" ]; then
            echo -e "${YELLOW}警告: 预选 VLESS 端口 ${ORIG_VLESS_PORT} 已被其他程序占用，已自动调整为 ${VLESS_PORT}${NC}"
        fi

        if [ "$PROTO_CHOICE" != "2" ]; then
            if [ -z "${SOCKS_PORT:-}" ]; then
                SOCKS_PORT=1080
            fi
            is_valid_port "$SOCKS_PORT" || die "生成的 SOCKS5 端口无效: $SOCKS_PORT"
            ORIG_SOCKS_PORT="$SOCKS_PORT"
            SOCKS_PORT="$(find_next_free_port "$SOCKS_PORT" "$VLESS_PORT")" || die "未找到可用的 SOCKS5 端口。"
            if [ "$SOCKS_PORT" != "$ORIG_SOCKS_PORT" ]; then
                echo -e "${YELLOW}警告: 预选 SOCKS5 端口 ${ORIG_SOCKS_PORT} 已冲突或被占用，已自动调整为 ${SOCKS_PORT}${NC}"
            fi
        fi
    fi

    echo -e "\n请选择 sing-box 安装方式:"
    echo "1. 从官方 apt 软件源安装 (推荐, 由源决定具体版本)"
    echo "2. 从 GitHub 下载最新的 1.14.x Release 离线安装"
    read -rp "请输入选项 [默认: 1]: " INSTALL_CHOICE
    INSTALL_CHOICE=${INSTALL_CHOICE:-1}
    if [ "$INSTALL_CHOICE" != "1" ] && [ "$INSTALL_CHOICE" != "2" ]; then
        echo -e "${YELLOW}无效选项，已回退到默认安装方式: 1${NC}"
        INSTALL_CHOICE=1
    fi

    echo -e "\n是否同时进行服务器网络性能与内核优化? (包括开启BBR、扩大连接数与缓冲区等限制)"
    echo "提升高并发跨境稳定性。推荐新服务器选择是 (Y)。"
    read -rp "请输入选项 [Y/n, 默认: Y]: " OPTIMIZE_CHOICE
    OPTIMIZE_CHOICE=${OPTIMIZE_CHOICE:-Y}

    # 1. 自动清理冲突版本 (解决 dpkg 报错)
    echo -e "\n正在检查并清理旧版本..."
    $SUDO systemctl stop sing-box &>/dev/null || true

    # 清理旧的防火墙端口放行规则，避免端口残留
    if [ -n "${OLD_VLESS_PORT:-}" ]; then
        echo "正在清理旧的 VLESS 防火墙规则 (端口: ${OLD_VLESS_PORT})..."
        cleanup_old_firewall_rules "$OLD_VLESS_PORT"
    fi
    if [ -n "${OLD_SOCKS_PORT:-}" ]; then
        echo "正在清理旧的 SOCKS5 防火墙规则 (端口: ${OLD_SOCKS_PORT})..."
        cleanup_old_firewall_rules "$OLD_SOCKS_PORT"
    fi
    $SUDO apt-mark unhold sing-box sing-box-beta >/dev/null 2>&1 || true
    $SUDO apt-get remove --purge sing-box sing-box-beta -y &>/dev/null || true
    $SUDO apt-get autoremove -y &>/dev/null || true

    # 2. 安装依赖并配置官方仓库
    $SUDO apt-get update -qq
    $SUDO apt-get install -y curl jq uuid-runtime openssl
    if ! command -v qrencode >/dev/null 2>&1; then
        $SUDO apt-get install -y qrencode >/dev/null 2>&1 || true
    fi
    $SUDO mkdir -p /etc/apt/keyrings
    $SUDO curl -fsSL https://sing-box.app/gpg.key -o /etc/apt/keyrings/sagernet.asc
    $SUDO chmod a+r /etc/apt/keyrings/sagernet.asc

    echo "Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc" | $SUDO tee /etc/apt/sources.list.d/sagernet.sources > /dev/null

    $SUDO apt-get update -qq

    if [ "$INSTALL_CHOICE" == "2" ]; then
        echo "正在从 GitHub 获取最新的 sing-box 1.14.x 版本..."
        local ARCH GITHUB_LATEST DOWNLOAD_URL FILE_NAME
        ARCH=$(dpkg --print-architecture)
        GITHUB_LATEST="$(get_latest_github_114_version || true)"
        if [ -z "$GITHUB_LATEST" ]; then
            echo -e "${RED}无法从 GitHub 获取最新版本，自动回退到 apt 软件源安装...${NC}"
            install_sing_box_apt_114
        else
            DOWNLOAD_URL="https://github.com/SagerNet/sing-box/releases/download/v${GITHUB_LATEST}/sing-box_${GITHUB_LATEST}_linux_${ARCH}.deb"
            FILE_NAME="/tmp/sing-box_${GITHUB_LATEST}_linux_${ARCH}.deb"
            echo "正在下载: ${DOWNLOAD_URL}"
            if curl -L --fail "$DOWNLOAD_URL" -o "$FILE_NAME"; then
                $SUDO dpkg -i "$FILE_NAME" || {
                    echo -e "${YELLOW}dpkg 安装失败，自动清理并回退到 apt 软件源安装...${NC}"
                    rm -f "$FILE_NAME"
                    install_sing_box_apt_114
                }
                rm -f "$FILE_NAME"
            else
                echo -e "${RED}包下载失败，自动回退到 apt 软件源安装...${NC}"
                install_sing_box_apt_114
            fi
        fi
    else
        echo "正在从 apt 软件源安装 sing-box 1.14.x 稳定版..."
        install_sing_box_apt_114
    fi

    # 锁定版本，避免被 apt upgrade 自动升级掉
    $SUDO apt-mark hold sing-box 2>/dev/null || true

    # 3. 服务器网络与内核优化 (可选)
    if [[ "$OPTIMIZE_CHOICE" =~ ^[Yy]$ || "$OPTIMIZE_CHOICE" == "" ]]; then
        echo -e "\n${CYAN}正在应用系统网络与内核优化...${NC}"
        if is_container; then
            echo -e "${YELLOW}检测到处于容器环境 (LXC/Docker)，无法修改宿主机内核网络参数。${NC}"
            echo -e "${YELLOW}已自动跳过内核网络优化参数配置。${NC}"
            $SUDO rm -f "${SYSCTL_FILE}"
        else
            $SUDO modprobe tcp_bbr 2>/dev/null || true
            local bbr_supported=0
            if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
                bbr_supported=1
            else
                echo -e "${YELLOW}警告: 当前内核不支持 BBR，已自动跳过 BBR/fq 拥塞控制设置。${NC}"
            fi

            local MEM_TOTAL_KB BUF_BYTES TCP_BUF_MAX
            MEM_TOTAL_KB="$(awk '/MemTotal/ {print $2}' /proc/meminfo)"
            BUF_BYTES=$((MEM_TOTAL_KB * 5 / 100 * 1024))
            [ "$BUF_BYTES" -lt 16777216 ] && BUF_BYTES=16777216
            [ "$BUF_BYTES" -gt 67108864 ] && BUF_BYTES=67108864
            TCP_BUF_MAX=$((BUF_BYTES / 2))
            [ "$TCP_BUF_MAX" -lt 8388608 ] && TCP_BUF_MAX=8388608

            local sysctl_params=(
                "net.core.default_qdisc=fq"
                "net.ipv4.tcp_congestion_control=bbr"
                "net.core.somaxconn=4096"
                "net.core.netdev_max_backlog=16384"
                "net.ipv4.tcp_max_syn_backlog=16384"
                "net.core.rmem_max=${BUF_BYTES}"
                "net.core.wmem_max=${BUF_BYTES}"
                "net.ipv4.tcp_rmem=4096 87380 ${TCP_BUF_MAX}"
                "net.ipv4.tcp_wmem=4096 65536 ${TCP_BUF_MAX}"
                "net.ipv4.udp_rmem_min=16384"
                "net.ipv4.udp_wmem_min=16384"
                "net.ipv4.tcp_notsent_lowat=16384"
                "net.ipv4.tcp_slow_start_after_idle=0"
                "net.ipv4.tcp_fastopen=3"
                "net.ipv4.tcp_mtu_probing=1"
                "net.ipv4.tcp_syncookies=1"
                "net.ipv4.ip_local_port_range=32768 65535"
            )

            local sysctl_content="# === 通用代理服务端高并发优化 ===\n"
            local param key val
            for param in "${sysctl_params[@]}"; do
                key="${param%%=*}"
                val="${param#*=}"
                if [ "$bbr_supported" -eq 0 ] && { [ "$key" = "net.core.default_qdisc" ] || [ "$key" = "net.ipv4.tcp_congestion_control" ]; }; then
                    continue
                fi
                if $SUDO sysctl "$key" >/dev/null 2>&1; then
                    sysctl_content+="${key}=${val}\n"
                else
                    echo -e "${YELLOW}警告: 内核不支持参数 ${key}，已自动跳过。${NC}"
                fi
            done

            echo -e "${sysctl_content}" | $SUDO tee "${SYSCTL_FILE}" > /dev/null

            if $SUDO sysctl --system > /dev/null; then
                echo -e "${GREEN}✓ sysctl 网络参数已生效。${NC}"
            else
                echo -e "${YELLOW}警告: sysctl 网络参数在应用时产生部分错误，已自动忽略。${NC}"
            fi
        fi

        $SUDO mkdir -p /etc/security/limits.d
        $SUDO tee "${LIMITS_FILE}" > /dev/null << 'EOF'

# proxy server: raise open file limit
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF
        echo -e "${GREEN}✓ 内核参数与文件描述符(ulimit)优化完成！${NC}"
    fi

    # 4. 自动创建用户并设置权限
    if ! id sing-box &>/dev/null; then
        $SUDO useradd --system --no-create-home --shell /usr/sbin/nologin sing-box
    fi
    $SUDO mkdir -p /var/lib/sing-box /etc/sing-box
    $SUDO chown -R sing-box:sing-box /var/lib/sing-box /etc/sing-box

    # 5. 自动生成 Reality 密钥对、UUID、IP 及优选 SNI
    UUID=$(sing-box generate uuid)
    local KEYS
    KEYS=$(sing-box generate reality-keypair)
    PRIVATE_KEY=$(echo "$KEYS" | grep "PrivateKey" | awk -F': ' '{print $2}')
    PUBLIC_KEY=$(echo "$KEYS" | grep "PublicKey" | awk -F': ' '{print $2}')
    [ -n "$UUID" ] || die "UUID 生成失败。"
    [ -n "$PRIVATE_KEY" ] || die "Reality 私钥为空，密钥对生成失败。"
    [ -n "$PUBLIC_KEY" ] || die "Reality 公钥为空，密钥对生成失败。"
    SHORT_ID=$(openssl rand -hex 8)

    SERVER_IP="$(get_public_ip)"
    [ -n "$SERVER_IP" ] || die "无法获取服务器 IPv4 地址，请检查网络后重试。"
    SERVER_IP6="$(get_public_ip6)"

    if [ "$PROTO_CHOICE" != "2" ]; then
        SOCKS_USER=$(openssl rand -hex 4)
        SOCKS_PASS=$(openssl rand -hex 16)
    fi

    local COUNTRY_CODE DEFAULT_NODE_NAME DEFAULT_SNI INPUT_SNI FORCE_SNI
    echo -e "\n${CYAN}正在检测服务器归属地并优选可用 TLS 1.3 SNI...${NC}"
    COUNTRY_CODE="$(get_country_code "$SERVER_IP")"
    DEFAULT_SNI="$(select_default_sni "${COUNTRY_CODE:-OTHER}")"
    if [ -n "$COUNTRY_CODE" ]; then
        echo -e "${GREEN}✓ 检测到 IP 归属: ${COUNTRY_CODE}，自动优选 SNI: ${DEFAULT_SNI}${NC}"
        DEFAULT_NODE_NAME="${COUNTRY_CODE}-${SERVER_IP}"
    else
        echo -e "${GREEN}✓ 自动优选 SNI: ${DEFAULT_SNI}${NC}"
        DEFAULT_NODE_NAME="${SERVER_IP}"
    fi

    read -rp "请输入节点名称 [默认: ${DEFAULT_NODE_NAME}]: " NODE_NAME
    NODE_NAME="${NODE_NAME:-$DEFAULT_NODE_NAME}"

    while true; do
        read -rp "请输入 SNI 域名 [默认: ${DEFAULT_SNI}]: " INPUT_SNI
        SNI="$(normalize_sni "${INPUT_SNI:-$DEFAULT_SNI}")"
        if [ -z "$SNI" ]; then
            echo -e "${YELLOW}SNI 域名不能为空，请重新输入。${NC}"
            continue
        fi
        if [ "$SNI" = "$DEFAULT_SNI" ]; then
            break
        fi
        if check_sni_tls13 "$SNI"; then
            echo -e "${GREEN}✓ 自定义 SNI (${SNI}) TLS 1.3 握手校验通过。${NC}"
            break
        else
            echo -e "${YELLOW}警告: 域名 ${SNI} 未通过 TLS 1.3 握手校验（可能不可达或不支持 TLS 1.3）。${NC}"
            read -rp "是否仍要强制使用该 SNI？[y/N]: " FORCE_SNI
            if [[ "${FORCE_SNI:-}" =~ ^[Yy]$ ]]; then
                break
            fi
        fi
    done

    # 6. 自动写入 JSON 配置文件
    cat <<EOF | $SUDO tee "$CONFIG_FILE" > /dev/null
{
  "log": { "level": "info", "timestamp": true },
  "dns": {
    "servers": [
      { "type": "local", "tag": "local" },
      { "type": "udp", "tag": "proxy", "server": "1.1.1.1" }
    ],
    "rules": [
      { "rule_set": "geosite-cn", "server": "local" }
    ],
    "final": "proxy",
    "strategy": "prefer_ipv4"
  },
  "inbounds": [
    {
      "tag": "VLESS-Vision-Reality",
      "type": "vless",
      "listen": "::",
      "listen_port": $VLESS_PORT,
      "users": [ { "uuid": "$UUID", "flow": "xtls-rprx-vision" } ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$SNI", "server_port": 443 },
          "private_key": "$PRIVATE_KEY",
          "short_id": ["$SHORT_ID"]
        }
      }
    }$(if [ "$PROTO_CHOICE" != "2" ]; then echo ",
    {
      \"tag\": \"SOCKS5-Proxy\",
      \"type\": \"socks\",
      \"listen\": \"::\",
      \"listen_port\": $SOCKS_PORT,
      \"users\": [ { \"username\": \"$SOCKS_USER\", \"password\": \"$SOCKS_PASS\" } ]
    }"; fi)
  ],
  "outbounds": [
    { "tag": "直接出站", "type": "direct" }
  ],
  "route": {
    "default_domain_resolver": {
      "server": "local",
      "strategy": "prefer_ipv4"
    },
    "rules": [
      { "action": "sniff" },
      { "protocol": "bittorrent", "action": "reject" },
      { "ip_is_private": true, "outbound": "直接出站" },
      { "rule_set": ["geosite-cn", "geoip-cn"], "outbound": "直接出站" }
    ],
    "rule_set": [
      {
        "tag": "geosite-cn", "type": "remote", "format": "binary",
        "url": "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/cn.srs"
      },
      {
        "tag": "geoip-cn", "type": "remote", "format": "binary",
        "url": "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/cn.srs"
      }
    ],
    "final": "直接出站"
  }
}
EOF

    # 7. 自动格式化、校验并启动
    $SUDO sing-box format -w -c "$CONFIG_FILE"
    if $SUDO sing-box check -c "$CONFIG_FILE"; then
        if [[ "$OPTIMIZE_CHOICE" =~ ^[Yy]$ || "$OPTIMIZE_CHOICE" == "" ]]; then
            $SUDO mkdir -p "${SYSTEMD_DROPIN_DIR}"
            $SUDO tee "${SYSTEMD_LIMITS_FILE}" > /dev/null << 'EOF'
[Service]
LimitNOFILE=1048576
EOF
        fi
        $SUDO systemctl daemon-reload >/dev/null 2>&1 || true
        $SUDO systemctl enable --now sing-box

        # 8. 生成并保存节点信息与分享链接
        save_node_meta
        build_share_links

        local OUTPUT_TXT="${HOME}/sing-box.txt"
        install -m 600 /dev/null "$OUTPUT_TXT"
        {
            echo "==================== VLESS Reality (IPv4) ===================="
            echo "$VLESS_LINK"
            echo ""
            echo "==================== Clash / Mihomo (IPv4) ==================="
            echo "$CLASH_LINK"
            if [ -n "$VLESS_LINK6" ]; then
                echo ""
                echo "==================== VLESS Reality (IPv6) ===================="
                echo "$VLESS_LINK6"
                echo ""
                echo "==================== Clash / Mihomo (IPv6) ==================="
                echo "$CLASH_LINK6"
            fi
            if [ -n "$SOCKS_LINK" ]; then
                echo ""
                echo "==================== SOCKS5 代理 (IPv4) ======================"
                echo "$SOCKS_LINK"
                if [ -n "$SOCKS_LINK6" ]; then
                    echo ""
                    echo "==================== SOCKS5 代理 (IPv6) ======================"
                    echo "$SOCKS_LINK6"
                fi
            fi
            echo "=============================================================="
        } > "$OUTPUT_TXT"

        local firewall_configured=0

        # 1. 自动配置 UFW 防火墙
        if command -v ufw >/dev/null 2>&1 && $SUDO ufw status | grep -q "Status: active"; then
            $SUDO ufw allow "${VLESS_PORT}/tcp" >/dev/null 2>&1 || true
            if [ "$PROTO_CHOICE" != "2" ]; then
                $SUDO ufw allow "${SOCKS_PORT}/tcp" >/dev/null 2>&1 || true
            fi
            echo -e "${GREEN}✓ UFW 防火墙规则已自动添加${NC}"
            firewall_configured=1
        fi

        # 2. 自动配置 firewalld 防火墙
        if [ "$firewall_configured" -eq 0 ] && command -v firewall-cmd >/dev/null 2>&1 && $SUDO firewall-cmd --state >/dev/null 2>&1; then
            $SUDO firewall-cmd --zone=public --add-port="${VLESS_PORT}/tcp" --permanent >/dev/null 2>&1 || true
            if [ "$PROTO_CHOICE" != "2" ]; then
                $SUDO firewall-cmd --zone=public --add-port="${SOCKS_PORT}/tcp" --permanent >/dev/null 2>&1 || true
            fi
            $SUDO firewall-cmd --reload >/dev/null 2>&1 || true
            echo -e "${GREEN}✓ Firewalld 防火墙规则已自动添加${NC}"
            firewall_configured=1
        fi

        # 3. 自动配置 iptables 与 ip6tables 防火墙
        if [ "$firewall_configured" -eq 0 ] && command -v iptables >/dev/null 2>&1; then
            local iptables_changed=0 saved=0

            if ! $SUDO iptables -C INPUT -p tcp --dport "$VLESS_PORT" -j ACCEPT >/dev/null 2>&1; then
                $SUDO iptables -I INPUT -p tcp --dport "$VLESS_PORT" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || true
            fi
            if [ "$PROTO_CHOICE" != "2" ]; then
                if ! $SUDO iptables -C INPUT -p tcp --dport "$SOCKS_PORT" -j ACCEPT >/dev/null 2>&1; then
                    $SUDO iptables -I INPUT -p tcp --dport "$SOCKS_PORT" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || true
                fi
            fi

            if command -v ip6tables >/dev/null 2>&1; then
                if ! $SUDO ip6tables -C INPUT -p tcp --dport "$VLESS_PORT" -j ACCEPT >/dev/null 2>&1; then
                    $SUDO ip6tables -I INPUT -p tcp --dport "$VLESS_PORT" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || true
                fi
                if [ "$PROTO_CHOICE" != "2" ]; then
                    if ! $SUDO ip6tables -C INPUT -p tcp --dport "$SOCKS_PORT" -j ACCEPT >/dev/null 2>&1; then
                        $SUDO ip6tables -I INPUT -p tcp --dport "$SOCKS_PORT" -j ACCEPT >/dev/null 2>&1 && iptables_changed=1 || true
                    fi
                fi
            fi

            if [ "$iptables_changed" -eq 1 ]; then
                if ! command -v netfilter-persistent >/dev/null 2>&1; then
                    if command -v apt-get >/dev/null 2>&1; then
                        echo "检测到未安装 netfilter-persistent，正在尝试自动安装以持久化防火墙规则..."
                        echo iptables-persistent iptables-persistent/autosave_v4 boolean true | $SUDO debconf-set-selections >/dev/null 2>&1 || true
                        echo iptables-persistent iptables-persistent/autosave_v6 boolean true | $SUDO debconf-set-selections >/dev/null 2>&1 || true
                        $SUDO apt-get update -qq
                        DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y iptables-persistent >/dev/null 2>&1 || true
                    elif command -v yum >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1; then
                        echo "检测到未安装 iptables-services，正在尝试自动安装以持久化防火墙规则..."
                        $SUDO dnf install -y iptables-services >/dev/null 2>&1 || $SUDO yum install -y iptables-services >/dev/null 2>&1 || true
                        $SUDO systemctl enable iptables >/dev/null 2>&1 || true
                        $SUDO systemctl start iptables >/dev/null 2>&1 || true
                    fi
                fi

                if command -v netfilter-persistent >/dev/null 2>&1; then
                    $SUDO netfilter-persistent save >/dev/null 2>&1 && saved=1 || true
                elif command -v service >/dev/null 2>&1 && $SUDO service iptables-persistent status >/dev/null 2>&1; then
                    $SUDO service iptables-persistent save >/dev/null 2>&1 && saved=1 || true
                elif command -v systemctl >/dev/null 2>&1 && $SUDO systemctl is-active iptables >/dev/null 2>&1; then
                    $SUDO service iptables save >/dev/null 2>&1 && saved=1 || true
                fi

                if [ "$saved" -eq 1 ]; then
                    echo -e "${GREEN}✓ iptables/ip6tables 防火墙规则已自动添加并保存${NC}"
                else
                    echo -e "${YELLOW}✓ iptables/ip6tables 防火墙规则已临时添加，但未持久化保存。${NC}"
                    echo -e "${YELLOW}提示: 重启后规则可能会失效。建议安装 iptables-persistent (Debian/Ubuntu) 或 iptables-services (CentOS/RHEL) 并手动保存规则。${NC}"
                fi
            else
                echo -e "${GREEN}✓ iptables/ip6tables 防火墙规则已存在，无需重复添加${NC}"
            fi

            # 4. 同步到 1Panel 防火墙后台（如果检测到 1Panel）
            if [ -f "/opt/1panel/db/agent.db" ] && [ -d "/opt/1panel/firewall" ]; then
                echo "检测到系统安装了 1Panel 面板，正在同步放行端口到 1Panel 防火墙..."

                local rules_file="/opt/1panel/firewall/1panel_basic.rules"
                if $SUDO test -f "$rules_file"; then
                    if ! $SUDO grep -q "dport ${VLESS_PORT} " "$rules_file"; then
                        if $SUDO grep -q "^COMMIT" "$rules_file"; then
                            $SUDO sed -i "/^COMMIT/i -A 1PANEL_BASIC -p tcp -m tcp --dport ${VLESS_PORT} -j ACCEPT" "$rules_file"
                        else
                            echo "-A 1PANEL_BASIC -p tcp -m tcp --dport ${VLESS_PORT} -j ACCEPT" | $SUDO tee -a "$rules_file" >/dev/null
                        fi
                    fi
                    if [ "$PROTO_CHOICE" != "2" ]; then
                        if ! $SUDO grep -q "dport ${SOCKS_PORT} " "$rules_file"; then
                            if $SUDO grep -q "^COMMIT" "$rules_file"; then
                                $SUDO sed -i "/^COMMIT/i -A 1PANEL_BASIC -p tcp -m tcp --dport ${SOCKS_PORT} -j ACCEPT" "$rules_file"
                            else
                                echo "-A 1PANEL_BASIC -p tcp -m tcp --dport ${SOCKS_PORT} -j ACCEPT" | $SUDO tee -a "$rules_file" >/dev/null
                            fi
                        fi
                    fi
                fi

                local db_file="/opt/1panel/db/agent.db"
                $SUDO python3 -c "
import sqlite3, datetime
try:
    conn = sqlite3.connect('$db_file')
    cursor = conn.cursor()
    now = datetime.datetime.now().strftime('%Y-%m-%d %H:%M:%S')

    cursor.execute(\"SELECT COUNT(*) FROM firewalls WHERE port='${VLESS_PORT}'\")
    if cursor.fetchone()[0] == 0:
        cursor.execute('''
        INSERT INTO firewalls (created_at, updated_at, type, port, address, chain, protocol, src_ip, src_port, dst_ip, dst_port, strategy, description)
        VALUES (?, ?, 'port', '${VLESS_PORT}', '', 'INPUT', 'tcp', '', '', '', '', 'accept', 'sing-box VLESS Reality')
        ''', (now, now))

    if '${PROTO_CHOICE}' != '2':
        cursor.execute(\"SELECT COUNT(*) FROM firewalls WHERE port='${SOCKS_PORT}'\")
        if cursor.fetchone()[0] == 0:
            cursor.execute('''
            INSERT INTO firewalls (created_at, updated_at, type, port, address, chain, protocol, src_ip, src_port, dst_ip, dst_port, strategy, description)
            VALUES (?, ?, 'port', '${SOCKS_PORT}', '', 'INPUT', 'tcp', '', '', '', '', 'accept', 'sing-box SOCKS5 Proxy')
            ''', (now, now))

    conn.commit()
    conn.close()
except Exception as e:
    print('1Panel DB sync warning:', e)
" >/dev/null 2>&1 || true

                $SUDO systemctl restart 1panel-core >/dev/null 2>&1 || true
                echo -e "${GREEN}✓ 已同步放行端口至 1Panel 防火墙后台${NC}"
            fi
        fi

        install_self

        echo -e "\n${GREEN}自动部署完成！${NC}"
        echo -e "配置已保存至: ${OUTPUT_TXT}"
        echo -e "节点元信息保存至: ${NODE_META_FILE}"
        print_node_info
        show_firewall_summary
    else
        die "校验失败，请检查配置文件内容。"
    fi
}

main() {
    local invoked_as
    invoked_as="$(basename "$0")"
    case "${1:-}" in
        info)
            show_info
            ;;
        status)
            show_status
            ;;
        restart)
            restart_service
            ;;
        uninstall)
            uninstall_sing_box
            ;;
        menu|manage)
            show_menu
            ;;
        install)
            do_install
            ;;
        "")
            if [ "$invoked_as" = "sb" ] || [ "$invoked_as" = "sing-box-manage.sh" ]; then
                show_menu
            else
                do_install
            fi
            ;;
        *)
            echo "用法: $invoked_as [install|info|status|restart|uninstall|menu]" >&2
            exit 1
            ;;
    esac
}

main "${1:-}"
