#!/usr/bin/env bash
# legend.sh — SS / Reality 节点面板
# 用途：在不能安装 3x-ui、不能绑定域名的 VPS 上创建 SS 或 Reality 节点，链接直连 IP。
umask 077

XRAY_CONFIG="/usr/local/etc/xray/config.json"
ENV_FILE="/usr/local/etc/xray/node.env"
LEGEND_BIN="/usr/local/bin/legend"

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

SERVER_IP=""
SS_ENABLED="0"
SS_PORT=""
SS_METHOD=""
SS_PASS=""
REALITY_ENABLED="0"
REALITY_PORT="443"
REALITY_SNI="aws.amazon.com"
REALITY_UUID=""
REALITY_PRIVATE_KEY=""
REALITY_PUBLIC_KEY=""
REALITY_SHORT_ID=""

load_env() {
    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
}

save_env() {
    mkdir -p "$(dirname "$ENV_FILE")"
    cat << EOF > "$ENV_FILE"
SERVER_IP="${SERVER_IP}"
SS_ENABLED="${SS_ENABLED:-0}"
SS_PORT="${SS_PORT}"
SS_METHOD="${SS_METHOD}"
SS_PASS="${SS_PASS}"
REALITY_ENABLED="${REALITY_ENABLED:-0}"
REALITY_PORT="${REALITY_PORT:-443}"
REALITY_SNI="${REALITY_SNI:-aws.amazon.com}"
REALITY_UUID="${REALITY_UUID}"
REALITY_PRIVATE_KEY="${REALITY_PRIVATE_KEY}"
REALITY_PUBLIC_KEY="${REALITY_PUBLIC_KEY}"
REALITY_SHORT_ID="${REALITY_SHORT_ID}"
EOF
    chmod 600 "$ENV_FILE"
}

get_public_ip() {
    local ip
    ip=$(curl -fsSL4 --max-time 5 https://api.ipify.org 2>/dev/null) && [[ -n "$ip" ]] && { echo "$ip"; return; }
    ip=$(curl -fsSL6 --max-time 5 https://api64.ipify.org 2>/dev/null) && [[ -n "$ip" ]] && { echo "$ip"; return; }
    hostname -I 2>/dev/null | awk '{print $1}'
}

install_xray() {
    echo -e "${CYAN}正在安装 / 更新 Xray 内核到最新版...${NC}"
    bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install >/dev/null 2>&1
    command -v xray >/dev/null 2>&1
}

gen_ss_pass() {
    if [[ "$SS_METHOD" == "2022-blake3-aes-256-gcm" ]]; then
        SS_PASS=$(head -c 32 /dev/urandom | base64 | tr -d '\r\n')
    elif [[ "$SS_METHOD" == "2022-blake3-aes-128-gcm" ]]; then
        SS_PASS=$(head -c 16 /dev/urandom | base64 | tr -d '\r\n')
    else
        SS_PASS=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \r\n')
    fi
}

write_config() {
    mkdir -p "$(dirname "$XRAY_CONFIG")"
    [[ -f "$XRAY_CONFIG" ]] && cp -f "$XRAY_CONFIG" "${XRAY_CONFIG}.bak"
    local inbounds=""
    if [[ "$SS_ENABLED" == "1" ]]; then
        inbounds="{
      \"tag\": \"ss-in\",
      \"listen\": \"0.0.0.0\",
      \"port\": ${SS_PORT},
      \"protocol\": \"shadowsocks\",
      \"settings\": {
        \"method\": \"${SS_METHOD}\",
        \"password\": \"${SS_PASS}\",
        \"network\": \"tcp,udp\"
      }
    }"
    fi
    if [[ "$REALITY_ENABLED" == "1" ]]; then
        [[ -n "$inbounds" ]] && inbounds="${inbounds},"
        inbounds="${inbounds}
    {
      \"tag\": \"reality-in\",
      \"listen\": \"0.0.0.0\",
      \"port\": ${REALITY_PORT},
      \"protocol\": \"vless\",
      \"settings\": {
        \"clients\": [{ \"id\": \"${REALITY_UUID}\", \"flow\": \"xtls-rprx-vision\" }],
        \"decryption\": \"none\"
      },
      \"streamSettings\": {
        \"network\": \"tcp\",
        \"security\": \"reality\",
        \"realitySettings\": {
          \"show\": false,
          \"dest\": \"${REALITY_SNI}:443\",
          \"xver\": 0,
          \"serverNames\": [\"${REALITY_SNI}\"],
          \"privateKey\": \"${REALITY_PRIVATE_KEY}\",
          \"shortIds\": [\"${REALITY_SHORT_ID}\"]
        }
      },
      \"sniffing\": { \"enabled\": true, \"destOverride\": [\"http\", \"tls\", \"quic\"] }
    }"
    fi
    cat << EOF > "$XRAY_CONFIG"
{
  "log": { "loglevel": "warning" },
  "inbounds": [${inbounds}
  ],
  "outbounds": [
    { "tag": "direct", "protocol": "freedom" }
  ]
}
EOF
    chmod 600 "$XRAY_CONFIG"
    if ! xray run -test -c "$XRAY_CONFIG" >/dev/null 2>&1; then
        echo -e "${RED}Xray 配置校验失败，请检查端口与加密方式。${NC}"
        [[ -f "${XRAY_CONFIG}.bak" ]] && cp -f "${XRAY_CONFIG}.bak" "$XRAY_CONFIG" && systemctl restart xray
        return 1
    fi
    systemctl enable xray >/dev/null 2>&1
    systemctl restart xray
    sleep 1
    if ! systemctl is-active --quiet xray; then
        echo -e "${RED}Xray 启动失败，正在回滚到上一份配置...${NC}"
        if [[ -f "${XRAY_CONFIG}.bak" ]]; then
            cp -f "${XRAY_CONFIG}.bak" "$XRAY_CONFIG"
            systemctl restart xray
            systemctl is-active --quiet xray && echo -e "${GREEN}已回滚，旧节点恢复。${NC}"
        fi
        journalctl -u xray -n 10 --no-pager
        return 1
    fi
}

show_info() {
    if [[ "$SS_ENABLED" != "1" ]]; then
        if [[ "$REALITY_ENABLED" == "1" ]]; then
            [[ -z "$SERVER_IP" ]] && SERVER_IP=$(get_public_ip)
            show_reality_info
        else
            echo -e "${RED}尚未安装任何节点。${NC}"
        fi
        return
    fi
    local fresh_ip
    fresh_ip=$(get_public_ip)
    if [[ -n "$fresh_ip" && "$fresh_ip" != "$SERVER_IP" ]]; then
        SERVER_IP="$fresh_ip"
        save_env
    fi
    local fmt_ip="$SERVER_IP"
    [[ "$SERVER_IP" == *:* ]] && fmt_ip="[${SERVER_IP}]"
    local userinfo
    userinfo=$(printf '%s' "${SS_METHOD}:${SS_PASS}" | base64 | tr -d '\r\n' | tr '+/' '-_' | sed 's/=*$//')
    echo -e "\n${CYAN}========== Shadowsocks 节点信息 ==========${NC}"
    echo -e "  服务器 IP    : ${GREEN}${SERVER_IP}${NC}"
    echo -e "  端口         : ${GREEN}${SS_PORT}${NC}"
    echo -e "  加密方式     : ${GREEN}${SS_METHOD}${NC}"
    echo -e "  密码         : ${GREEN}${SS_PASS}${NC}"
    echo -e "  导入链接     : ${GREEN}ss://${userinfo}@${fmt_ip}:${SS_PORT}#Shadowsocks${NC}"
    echo -e "${CYAN}===========================================${NC}"
    show_reality_info
}

show_reality_info() {
    [[ "$REALITY_ENABLED" != "1" ]] && return
    local fmt_ip="$SERVER_IP"
    [[ "$SERVER_IP" == *:* ]] && fmt_ip="[${SERVER_IP}]"
    echo -e "\n${CYAN}========== Reality 节点信息 ==========${NC}"
    echo -e "  服务器 IP    : ${GREEN}${SERVER_IP}${NC}"
    echo -e "  端口         : ${GREEN}${REALITY_PORT}${NC}"
    echo -e "  SNI          : ${GREEN}${REALITY_SNI}${NC}"
    echo -e "  UUID         : ${GREEN}${REALITY_UUID}${NC}"
    echo -e "  公钥         : ${GREEN}${REALITY_PUBLIC_KEY}${NC}"
    echo -e "  Short ID     : ${GREEN}${REALITY_SHORT_ID}${NC}"
    echo -e "  导入链接     : ${GREEN}vless://${REALITY_UUID}@${fmt_ip}:${REALITY_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${REALITY_SNI}&fp=chrome&pbk=${REALITY_PUBLIC_KEY}&sid=${REALITY_SHORT_ID}&type=tcp#Reality${NC}"
    echo -e "${CYAN}===========================================${NC}"
}

install_reality() {
    local ans keys
    if [[ "$SS_ENABLED" == "1" && "$SS_PORT" == "443" ]]; then
        echo -e "${RED}SS 已占用 443 端口，请先把 SS 改到其他端口。${NC}"; return
    fi
    if [[ "$REALITY_ENABLED" == "1" ]]; then
        read -rp "Reality 已安装，重新安装会生成新 UUID 与密钥，旧链接立即失效。确认继续？(y/N): " ans
        [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    fi
    install_xray || { echo -e "${RED}Xray 安装失败。${NC}"; return; }
    REALITY_PORT="443"
    REALITY_SNI="aws.amazon.com"
    REALITY_UUID=$(xray uuid 2>/dev/null || cat /proc/sys/kernel/random/uuid)
    keys=$(xray x25519)
    REALITY_PRIVATE_KEY=$(echo "$keys" | awk -F': ' '/PrivateKey|Private key/{print $2}')
    REALITY_PUBLIC_KEY=$(echo "$keys" | awk -F': ' '/PublicKey|Public key|Password/{print $2}')
    if [[ -z "$REALITY_PRIVATE_KEY" || -z "$REALITY_PUBLIC_KEY" ]]; then
        echo -e "${RED}Reality 密钥生成失败。${NC}"; return
    fi
    REALITY_SHORT_ID=$(od -An -tx1 -N8 /dev/urandom | tr -d ' \r\n')
    REALITY_ENABLED="1"
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(get_public_ip)
    save_env
    write_config || return
    echo -e "${GREEN}Reality 节点安装成功。${NC}"
    show_reality_info
}

install_ss() {
    local port method_opt ans
    read -rp "请输入 SS 端口 [默认 8388]: " port
    SS_PORT="${port:-8388}"
    if ! [[ "$SS_PORT" =~ ^[0-9]+$ ]] || (( SS_PORT < 1 || SS_PORT > 65535 )); then
        echo -e "${RED}端口无效。${NC}"; return
    fi
    echo "请选择加密方式:"
    echo "  1) 2022-blake3-aes-256-gcm (推荐)"
    echo "  2) aes-256-gcm"
    read -rp "请选择 [1-2，默认 1]: " method_opt
    case "$method_opt" in
        2) SS_METHOD="aes-256-gcm" ;;
        *) SS_METHOD="2022-blake3-aes-256-gcm" ;;
    esac
    if [[ "$SS_ENABLED" == "1" ]]; then
        read -rp "SS 已安装，重新安装会生成新密码，旧链接立即失效。确认继续？(y/N): " ans
        [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    fi
    install_xray || { echo -e "${RED}Xray 安装失败。${NC}"; return; }
    gen_ss_pass
    SS_ENABLED="1"
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(get_public_ip)
    save_env
    write_config || return
    echo -e "${GREEN}SS 节点安装成功。${NC}"
    show_info
}

change_port() {
    [[ "$SS_ENABLED" != "1" ]] && { echo -e "${RED}尚未安装 SS 节点。${NC}"; return; }
    local port
    read -rp "请输入新端口 [当前 ${SS_PORT}]: " port
    [[ -z "$port" ]] && return
    if ! [[ "$port" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        echo -e "${RED}端口无效。${NC}"; return
    fi
    SS_PORT="$port"
    save_env
    write_config || return
    echo -e "${GREEN}端口已修改。${NC}"
    show_info
}

reset_pass() {
    [[ "$SS_ENABLED" != "1" ]] && { echo -e "${RED}尚未安装 SS 节点。${NC}"; return; }
    local ans
    read -rp "重置密码后旧链接立即失效。确认继续？(y/N): " ans
    [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    gen_ss_pass
    save_env
    write_config || return
    echo -e "${GREEN}密码已重置。${NC}"
    show_info
}

delete_reality() {
    [[ "$REALITY_ENABLED" != "1" ]] && { echo -e "${RED}Reality 未安装。${NC}"; return; }
    local ans
    read -rp "确认删除 Reality 节点？SS 节点不受影响。(y/N): " ans
    [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    REALITY_ENABLED="0"
    REALITY_UUID=""
    REALITY_PRIVATE_KEY=""
    REALITY_PUBLIC_KEY=""
    REALITY_SHORT_ID=""
    save_env
    if [[ "$SS_ENABLED" == "1" ]]; then
        write_config || return
    else
        systemctl stop xray >/dev/null 2>&1
        rm -f "$XRAY_CONFIG"
    fi
    echo -e "${GREEN}Reality 节点已删除。${NC}"
}

uninstall_all() {
    local ans
    read -rp "确认卸载 SS / Reality 节点、Xray 内核与 legend 面板？(y/N): " ans
    [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    systemctl stop xray >/dev/null 2>&1
    systemctl disable xray >/dev/null 2>&1
    rm -f /etc/systemd/system/xray.service /etc/systemd/system/xray@.service
    rm -rf /usr/local/etc/xray /usr/local/share/xray
    rm -f /usr/local/bin/xray "$LEGEND_BIN"
    systemctl daemon-reload >/dev/null 2>&1
    echo -e "${GREEN}SS / Reality 节点、Xray 内核与 legend 面板已卸载（系统日志与基础工具保留）。${NC}"
    exit 0
}

main_menu() {
    while true; do
        load_env
        echo -e "\n${CYAN}========== legend 节点面板 ==========${NC}"
        if [[ "$SS_ENABLED" == "1" ]]; then
            echo -e "  SS 状态: ${GREEN}已安装${NC}  端口: ${SS_PORT}  加密: ${SS_METHOD}"
        else
            echo -e "  SS 状态: ${RED}未安装${NC}"
        fi
        if [[ "$REALITY_ENABLED" == "1" ]]; then
            echo -e "  Reality 状态: ${GREEN}已安装${NC}  端口: ${REALITY_PORT}  SNI: ${REALITY_SNI}"
        else
            echo -e "  Reality 状态: ${RED}未安装${NC}"
        fi
        echo "  1) 安装 / 重装 SS 节点"
        echo "  2) 安装 / 重装 Reality 节点 (443, SNI: aws.amazon.com)"
        echo "  3) 查看节点信息与导入链接"
        echo "  4) 修改 SS 端口"
        echo "  5) 重置 SS 密码"
        echo "  6) 重启服务"
        echo "  7) 删除 Reality 节点"
        echo "  8) 卸载"
        echo "  0) 退出"
        read -rp "请选择: " choice
        case "$choice" in
            1) install_ss ;;
            2) install_reality ;;
            3) show_info ;;
            4) change_port ;;
            5) reset_pass ;;
            6) systemctl restart xray && echo -e "${GREEN}已重启。${NC}" ;;
            7) delete_reality ;;
            8) uninstall_all ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效选择。${NC}" ;;
        esac
    done
}

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}请使用 root 运行此脚本。${NC}"
    exit 1
fi

if [[ "$(readlink -f "$0" 2>/dev/null)" != "$LEGEND_BIN" ]]; then
    if [[ -f "$0" ]]; then
        cp -f "$0" "$LEGEND_BIN" 2>/dev/null && chmod +x "$LEGEND_BIN"
    else
        curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/legend.sh -o "$LEGEND_BIN" 2>/dev/null && chmod +x "$LEGEND_BIN"
    fi
fi

load_env
# curl | bash 运行时 stdin 是脚本本身，菜单输入改从终端读，避免无限刷新
if [[ -e /dev/tty ]]; then
    exec < /dev/tty
fi
main_menu
