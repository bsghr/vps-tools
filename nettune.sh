#!/usr/bin/env bash
# nettune.sh - VPS 网络调优：检测 / 应用 / 回滚
#
# 只动真正有用的几层，不堆玄学参数：
#   拥塞控制 BBR + fq 队列、TCP/UDP 缓冲区（按内存分档）、
#   tcp_fastopen、tcp_mtu_probing、连接队列上限、conntrack（存在时）
# 不动：MTU、网卡 offload、tcp_tw_* 等过时参数；不装内核、不要求重启。
#
# 默认只检测不修改。--apply 才写 /etc/sysctl.d/99-nettune.conf，
# 写之前把原值备份到状态文件；--revert 按备份还原并删除配置。
# LXC/OpenVZ/Docker 等容器里内核参数由宿主机控制，--apply 默认拒绝，
# 确认宿主机允许时可加 --force 强行尝试（失败会逐项报告）。
#
# 用法：
#   bash nettune.sh              只检测（默认）
#   bash nettune.sh --apply      应用调优（需 root，会先确认）
#   bash nettune.sh --revert     回滚到应用前（需 root，会先确认）
#   加 --yes 跳过确认；--help 看说明。
# 仓库: https://github.com/bsghr/vps-tools

set -u

VERSION="1.0.0"
MODE="check"
ASSUME_YES=0
FORCE=0

CONF_FILE="${NETTUNE_SYSCTL_CONF:-/etc/sysctl.d/99-nettune.conf}"
STATE_FILE="${NETTUNE_STATE_FILE:-/etc/nettune.state}"
MEMINFO_FILE="${NETTUNE_MEMINFO:-/proc/meminfo}"

usage() {
    cat <<EOF
nettune $VERSION · VPS 网络调优（检测 / 应用 / 回滚）

用法:
  bash nettune.sh            只检测，报告当前值与建议值（默认，不修改）
  bash nettune.sh --apply    应用调优：备份原值后写入 $CONF_FILE
  bash nettune.sh --revert   回滚：按备份还原原值并删除配置文件
  --yes                      跳过确认提示
  --force                    容器环境也强行尝试应用（默认拒绝）
  --help                     本说明

说明:
  - 只调 BBR+fq、缓冲区（按内存分档）、fastopen、mtu_probing、
    连接队列与 conntrack，不装内核、不改 MTU、不要求重启。
  - 应用后立即生效；配置文件保证重启后仍生效。
  - 回滚会还原运行时参数并删掉配置文件，恢复到应用前状态。
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --apply) MODE="apply" ;;
        --revert) MODE="revert" ;;
        --check|--dry-run) MODE="check" ;;
        --yes|-y) ASSUME_YES=1 ;;
        --force) FORCE=1 ;;
        --help|-h) usage; exit 0 ;;
        *) echo "未知参数: $1（--help 看用法）" >&2; exit 2 ;;
    esac
    shift
done

# ---------- 环境探测 ----------
detect_virt() {
    if [ -n "${NETTUNE_VIRT:-}" ]; then echo "$NETTUNE_VIRT"; return; fi
    if command -v systemd-detect-virt >/dev/null 2>&1; then
        systemd-detect-virt 2>/dev/null || echo "unknown"
        return
    fi
    if [ -f /.dockerenv ]; then echo "docker"; return; fi
    if grep -qa 'container=lxc' /proc/1/environ 2>/dev/null; then echo "lxc"; return; fi
    echo "unknown"
}

is_container() {
    case "$1" in
        lxc|lxc-libvirt|openvz|docker|podman|systemd-nspawn|rkt|wsl) return 0 ;;
        *) return 1 ;;
    esac
}

mem_mb() {
    awk '/^MemTotal:/ {printf "%d", $2/1024}' "$MEMINFO_FILE" 2>/dev/null
}

default_iface() {
    if command -v ip >/dev/null 2>&1; then
        ip route show default 2>/dev/null | awk '{print $5; exit}'
    fi
}

cur_value() {
    sysctl -n "$1" 2>/dev/null | tr -s ' \t' ' ' | sed 's/^ //; s/ $//'
}

norm() {
    printf '%s' "$1" | tr -s ' \t' ' ' | sed 's/^ //; s/ $//'
}

# ---------- 参数表（按内存分档） ----------
MEM_MB=$(mem_mb); [ -n "$MEM_MB" ] || MEM_MB=1024
if [ "$MEM_MB" -lt 700 ]; then
    BUF=8388608; QUEUE=2048; CONNTRACK=65536; TIER="小内存档（<700MB）"
elif [ "$MEM_MB" -lt 1536 ]; then
    BUF=16777216; QUEUE=4096; CONNTRACK=131072; TIER="1GB 档"
elif [ "$MEM_MB" -lt 4096 ]; then
    BUF=33554432; QUEUE=4096; CONNTRACK=262144; TIER="2-4GB 档"
else
    BUF=67108864; QUEUE=8192; CONNTRACK=524288; TIER="大内存档（>4GB）"
fi

KEYS=()
TARGETS=()
NOTES=()
add_param() { KEYS+=("$1"); TARGETS+=("$2"); NOTES+=("$3"); }

add_param "net.core.default_qdisc" "fq" "BBR 需要 fq 做 pacing，成对开"
add_param "net.ipv4.tcp_congestion_control" "bbr" "拥塞控制"
add_param "net.core.rmem_max" "$BUF" "接收缓冲区上限，Hy2/QUIC 的 UDP 也吃这个"
add_param "net.core.wmem_max" "$BUF" "发送缓冲区上限"
add_param "net.ipv4.tcp_rmem" "4096 87380 $BUF" "TCP 接收缓冲区（长距离高带宽）"
add_param "net.ipv4.tcp_wmem" "4096 65536 $BUF" "TCP 发送缓冲区"
add_param "net.ipv4.udp_rmem_min" "8192" "UDP 接收缓冲下限"
add_param "net.ipv4.udp_wmem_min" "8192" "UDP 发送缓冲下限"
add_param "net.ipv4.tcp_fastopen" "3" "TCP Fast Open（客户端+服务端）"
add_param "net.ipv4.tcp_mtu_probing" "1" "MTU 黑洞探测，避免大包卡死"
add_param "net.ipv4.tcp_slow_start_after_idle" "0" "空闲后不重置拥塞窗口，利好长连接"
add_param "net.core.somaxconn" "$QUEUE" "监听队列上限"
add_param "net.core.netdev_max_backlog" "$QUEUE" "网卡接收队列上限"
add_param "net.ipv4.tcp_max_syn_backlog" "$QUEUE" "SYN 队列上限"
# conntrack 只在模块已加载、键存在时才纳入
if [ -n "$(cur_value net.netfilter.nf_conntrack_max)" ]; then
    add_param "net.netfilter.nf_conntrack_max" "$CONNTRACK" "连接跟踪表上限（转发/NAT 时）"
fi

ALL_KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.udp_rmem_min net.ipv4.udp_wmem_min net.ipv4.tcp_fastopen net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog net.netfilter.nf_conntrack_max"

VIRT=$(detect_virt)
IFACE=$(default_iface)

qdisc_kind() {
    [ -n "$IFACE" ] || return
    command -v tc >/dev/null 2>&1 || return
    tc qdisc show dev "$IFACE" 2>/dev/null | head -n 1 | awk '{print $2}'
}

print_header() {
    echo "nettune $VERSION · VPS 网络调优"
    echo "=================================================="
    echo "内核: $(uname -r)   虚拟化: $VIRT   内存: ${MEM_MB}MB（$TIER）"
    [ -n "$IFACE" ] && echo "默认网卡: $IFACE（当前队列: $(qdisc_kind || echo 未知)）"
    if is_container "$VIRT"; then
        echo "⚠️  容器环境：内核参数多由宿主机控制，应用可能被拒绝或不生效。"
    fi
    echo "--------------------------------------------------"
}

# ---------- 检测 ----------
do_check() {
    print_header
    local i key cur tgt ok=0 diff=0
    for i in "${!KEYS[@]}"; do
        key="${KEYS[$i]}"; tgt=$(norm "${TARGETS[$i]}"); cur=$(norm "$(cur_value "$key")")
        if [ -z "$cur" ]; then
            echo "  ❓ $key：读不到当前值（键不存在或无权限）"
            diff=$((diff + 1))
        elif [ "$cur" = "$tgt" ]; then
            echo "  ✅ $key = $cur"
            ok=$((ok + 1))
        else
            echo "  ⚠️  $key：当前 $cur → 建议 $tgt（${NOTES[$i]}）"
            diff=$((diff + 1))
        fi
    done
    # BBR 可用性
    local avail
    avail=$(cur_value net.ipv4.tcp_available_congestion_control)
    case " $avail " in
        *" bbr "*) echo "  BBR 模块: 已可用（可用算法: $avail）" ;;
        *) echo "  BBR 模块: 当前不可用（可用算法: ${avail:-未知}），--apply 时会尝试 modprobe tcp_bbr" ;;
    esac
    echo "--------------------------------------------------"
    if [ "$diff" -eq 0 ]; then
        echo "结论: 全部已是建议值，无需调优。"
    else
        echo "结论: $ok 项已达标，$diff 项可调。应用: bash nettune.sh --apply"
    fi
}

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local ans=""
    if [ -r /dev/tty ]; then
        printf '%s [y/N] ' "$1" > /dev/tty
        read -r ans < /dev/tty || ans=""
    else
        echo "无交互终端，请加 --yes 确认执行。" >&2
        return 1
    fi
    case "$ans" in y|Y|yes|YES) return 0 ;; *) echo "已取消。"; return 1 ;; esac
}

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "需要 root 权限执行 $MODE，请用 root 或 sudo 运行。" >&2
        exit 1
    fi
}

# ---------- 应用 ----------
do_apply() {
    require_root
    print_header
    if is_container "$VIRT" && [ "$FORCE" -ne 1 ]; then
        echo "容器环境（$VIRT）默认拒绝应用：参数由宿主机控制，改了也多半不生效。"
        echo "确认宿主机允许时加 --force 强行尝试。"
        exit 1
    fi
    confirm "将备份原值并写入 $CONF_FILE 后立即生效，继续？" || exit 0

    # 备份原值（只备份第一次，重复 apply 不覆盖原始备份）
    if [ ! -f "$STATE_FILE" ]; then
        local i
        : > "$STATE_FILE" || { echo "无法写状态文件 $STATE_FILE" >&2; exit 1; }
        chmod 600 "$STATE_FILE" 2>/dev/null
        for i in "${!KEYS[@]}"; do
            printf '%s\t%s\n' "${KEYS[$i]}" "$(norm "$(cur_value "${KEYS[$i]}")")" >> "$STATE_FILE"
        done
        printf '_iface\t%s\n' "$IFACE" >> "$STATE_FILE"
        printf '_qdisc\t%s\n' "$(qdisc_kind)" >> "$STATE_FILE"
        echo "原值已备份到 $STATE_FILE"
    else
        echo "已存在备份 $STATE_FILE，保留最初的原值不覆盖。"
    fi

    # BBR 模块
    local avail
    avail=$(cur_value net.ipv4.tcp_available_congestion_control)
    case " $avail " in
        *" bbr "*) ;;
        *)
            if command -v modprobe >/dev/null 2>&1; then
                modprobe tcp_bbr 2>/dev/null && echo "已加载 tcp_bbr 模块" \
                    || echo "⚠️  tcp_bbr 模块加载失败，BBR 一项可能不生效（内核不支持时无解，不装内核）"
            fi
            ;;
    esac

    # 写配置文件并应用
    mkdir -p "$(dirname "$CONF_FILE")" 2>/dev/null
    {
        echo "# nettune $VERSION 生成，--revert 可还原并删除本文件"
        local i
        for i in "${!KEYS[@]}"; do
            echo "${KEYS[$i]} = ${TARGETS[$i]}"
        done
    } > "$CONF_FILE" || { echo "无法写 $CONF_FILE" >&2; exit 1; }
    echo "已写入 $CONF_FILE，正在应用..."
    sysctl -p "$CONF_FILE" >/dev/null 2>&1

    # 现有网卡队列立即切换（default_qdisc 只对新网卡生效）
    if [ -n "$IFACE" ] && command -v tc >/dev/null 2>&1; then
        if tc qdisc replace dev "$IFACE" root fq 2>/dev/null; then
            echo "网卡 $IFACE 队列已切换为 fq"
        else
            echo "⚠️  网卡 $IFACE 队列切换失败，重启后会按 default_qdisc 生效"
        fi
    fi

    # 验证
    local i key cur tgt fail=0
    for i in "${!KEYS[@]}"; do
        key="${KEYS[$i]}"; tgt=$(norm "${TARGETS[$i]}"); cur=$(norm "$(cur_value "$key")")
        if [ "$cur" = "$tgt" ]; then
            echo "  ✅ $key = $cur"
        else
            echo "  ❌ $key：期望 $tgt，实际 ${cur:-读不到}"
            fail=$((fail + 1))
        fi
    done
    echo "--------------------------------------------------"
    if [ "$fail" -eq 0 ]; then
        echo "调优已全部生效。建议测一轮实际吞吐/延迟与调优前对比；不满意随时 --revert。"
    else
        echo "$fail 项未生效（容器限制或内核不支持）。其余项已生效；要全部还原用 --revert。"
    fi
}

# ---------- 回滚 ----------
do_revert() {
    require_root
    print_header
    confirm "将还原应用前的参数并删除 $CONF_FILE，继续？" || exit 0
    local restored=0 failed=0 key val iface="" qdisc=""
    if [ -f "$STATE_FILE" ]; then
        while IFS="$(printf '\t')" read -r key val; do
            case "$key" in
                _iface) iface="$val" ;;
                _qdisc) qdisc="$val" ;;
                *)
                    case " $ALL_KEYS " in
                        *" $key "*)
                            if [ -z "$val" ]; then
                                echo "  ⚠️  $key 应用前读不到原值，跳过（重启后恢复默认）"
                            elif sysctl -w "$key=$val" >/dev/null 2>&1; then
                                echo "  ✅ 已还原 $key = $val"
                                restored=$((restored + 1))
                            else
                                echo "  ❌ 还原失败 $key（原值: $val）"
                                failed=$((failed + 1))
                            fi
                            ;;
                        *) echo "  ⚠️  跳过未知键 $key" ;;
                    esac
                    ;;
            esac
        done < "$STATE_FILE"
        # 还原网卡队列
        if [ -n "$iface" ] && [ -n "$qdisc" ] && command -v tc >/dev/null 2>&1; then
            if tc qdisc replace dev "$iface" root "$qdisc" 2>/dev/null; then
                echo "  ✅ 网卡 $iface 队列已还原为 $qdisc"
            else
                echo "  ⚠️  网卡 $iface 队列还原失败（原队列 $qdisc），重启后恢复默认"
            fi
        fi
    else
        echo "⚠️  没有备份文件 $STATE_FILE，只能删配置文件，运行时参数需重启才恢复默认。"
    fi
    rm -f "$CONF_FILE" && echo "已删除 $CONF_FILE"
    if [ "$failed" -eq 0 ]; then
        rm -f "$STATE_FILE" && echo "已删除备份 $STATE_FILE"
        echo "回滚完成（还原 $restored 项）。"
    else
        echo "回滚部分失败（$failed 项），备份保留在 $STATE_FILE，可重试 --revert。"
    fi
}

case "$MODE" in
    check) do_check ;;
    apply) do_apply ;;
    revert) do_revert ;;
esac
