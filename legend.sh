#!/usr/bin/env bash
# legend.sh — Shadowsocks 节点面板（SS-only）
# 用途：在不能安装 3x-ui、不能绑定域名的 VPS 上创建 SS 节点，链接直连 IP。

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

load_env() {
    SERVER_IP=""
    SS_ENABLED="0"
    SS_PORT=""
    SS_METHOD=""
    SS_PASS=""
    [[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
}

save_env() {
    mkdir -p "$(dirname "$ENV_FILE")"
    chmod 755 "$(dirname "$ENV_FILE")"
    ( umask 077; cat << EOF > "$ENV_FILE"
SERVER_IP="${SERVER_IP}"
SS_ENABLED="${SS_ENABLED:-0}"
SS_PORT="${SS_PORT}"
SS_METHOD="${SS_METHOD}"
SS_PASS="${SS_PASS}"
EOF
    )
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
    local installer
    installer=$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh) || return 1
    bash -c "$installer" @ install >/dev/null 2>&1 || return 1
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
    chmod 755 "$(dirname "$XRAY_CONFIG")"
    [[ -f "$XRAY_CONFIG" ]] && cp -f "$XRAY_CONFIG" "${XRAY_CONFIG}.bak"
    local inbounds="{\"tag\":\"ss-in\",\"listen\":\"0.0.0.0\",\"port\":${SS_PORT},\"protocol\":\"shadowsocks\",\"settings\":{\"method\":\"${SS_METHOD}\",\"password\":\"${SS_PASS}\",\"network\":\"tcp,udp\"}}"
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
    chmod 644 "$XRAY_CONFIG"  # xray 服务以 nobody 运行，600 会导致 permission denied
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
        echo -e "${RED}尚未安装 SS 节点。${NC}"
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
}



install_ss() {
    local port method_opt ans
    read -rp "请输入 SS 端口 [默认 8388]: " port </dev/tty
    SS_PORT="${port:-8388}"
    if ! [[ "$SS_PORT" =~ ^[1-9][0-9]*$ ]] || (( SS_PORT > 65535 )); then
        echo -e "${RED}端口无效。${NC}"; return
    fi
    echo "请选择加密方式:"
    echo "  1) 2022-blake3-aes-256-gcm (推荐)"
    echo "  2) aes-256-gcm"
    read -rp "请选择 [1-2，默认 1]: " method_opt </dev/tty
    case "$method_opt" in
        2) SS_METHOD="aes-256-gcm" ;;
        *) SS_METHOD="2022-blake3-aes-256-gcm" ;;
    esac
    if [[ "$SS_ENABLED" == "1" ]]; then
        read -rp "SS 已安装，重新安装会生成新密码，旧链接立即失效。确认继续？(y/N): " ans </dev/tty
        [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    fi
    install_xray || { echo -e "${RED}Xray 安装失败。${NC}"; return; }
    gen_ss_pass
    [[ -z "$SERVER_IP" ]] && SERVER_IP=$(get_public_ip)
    write_config || return
    SS_ENABLED="1"
    save_env
    echo -e "${GREEN}SS 节点安装成功。${NC}"
    show_info
}

change_port() {
    [[ "$SS_ENABLED" != "1" ]] && { echo -e "${RED}尚未安装 SS 节点。${NC}"; return; }
    local port
    read -rp "请输入新端口 [当前 ${SS_PORT}]: " port </dev/tty
    [[ -z "$port" ]] && return
    if ! [[ "$port" =~ ^[1-9][0-9]*$ ]] || (( port > 65535 )); then
        echo -e "${RED}端口无效。${NC}"; return
    fi
    SS_PORT="$port"
    write_config || return
    save_env
    echo -e "${GREEN}端口已修改。${NC}"
    show_info
}

reset_pass() {
    [[ "$SS_ENABLED" != "1" ]] && { echo -e "${RED}尚未安装 SS 节点。${NC}"; return; }
    local ans
    read -rp "重置密码后旧链接立即失效。确认继续？(y/N): " ans </dev/tty
    [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    gen_ss_pass
    write_config || return
    save_env
    echo -e "${GREEN}密码已重置。${NC}"
    show_info
}


uninstall_all() {
    local ans
    read -rp "确认卸载 SS 节点、Xray 内核与 legend 面板？(y/N): " ans </dev/tty
    [[ "$ans" != "y" && "$ans" != "Y" ]] && return
    systemctl stop xray >/dev/null 2>&1
    systemctl disable xray >/dev/null 2>&1
    rm -f /etc/systemd/system/xray.service /etc/systemd/system/xray@.service
    rm -rf /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d
    rm -rf /usr/local/etc/xray /usr/local/share/xray
    rm -f /usr/local/bin/xray "$LEGEND_BIN"
    systemctl daemon-reload >/dev/null 2>&1
    echo -e "${GREEN}SS 节点、Xray 内核与 legend 面板已卸载（系统日志与基础工具保留）。${NC}"
    exit 0
}

main_menu() {
    while true; do
        load_env
        echo -e "\n${CYAN}========== legend SS 面板 ==========${NC}"
        if [[ "$SS_ENABLED" == "1" ]]; then
            echo -e "  状态: ${GREEN}已安装${NC}  端口: ${SS_PORT}  加密: ${SS_METHOD}"
        else
            echo -e "  状态: ${RED}未安装${NC}"
        fi
        echo "  1) 安装 / 重装 SS 节点"
        echo "  2) 查看节点信息与导入链接"
        echo "  3) 修改端口"
        echo "  4) 重置密码"
        echo "  5) 重启 SS 服务"
        echo "  6) 卸载"
        echo "  0) 退出"
        read -rp "请选择: " choice </dev/tty || exit 0
        case "$choice" in
            1) install_ss ;;
            2) show_info ;;
            3) change_port ;;
            4) reset_pass ;;
            5) systemctl restart xray && echo -e "${GREEN}已重启。${NC}" ;;
            6) uninstall_all ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效选择。${NC}" ;;
        esac
    done
}

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}请使用 root 运行此脚本。${NC}"
    exit 1
fi

SCRIPT_PATH="${BASH_SOURCE[0]:-}"
if [[ -z "$SCRIPT_PATH" || "$(readlink -f "$SCRIPT_PATH" 2>/dev/null)" != "$LEGEND_BIN" ]]; then
    if [[ -n "$SCRIPT_PATH" && -f "$SCRIPT_PATH" && "$(basename "$SCRIPT_PATH")" != "bash" && "$(basename "$SCRIPT_PATH")" != "sh" ]]; then
        cp -f "$SCRIPT_PATH" "$LEGEND_BIN" 2>/dev/null && chmod 755 "$LEGEND_BIN"
    else
        curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/legend.sh -o "$LEGEND_BIN" 2>/dev/null && chmod 755 "$LEGEND_BIN"
    fi
fi

if ! (: </dev/tty) 2>/dev/null; then
    echo -e "${RED}需要交互式终端运行此面板。${NC}" >&2
    exit 1
fi
load_env
main_menu
