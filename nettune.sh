#!/usr/bin/env bash
# nettune.sh - VPS 网络调优：检测 / 应用 / 回滚
#
# 标准档只动真正有用的几层：拥塞控制 BBR + fq 队列、TCP/UDP 缓冲区
# （按内存分档）、tcp_fastopen、tcp_mtu_probing、连接队列、conntrack。
# --extreme 极致档在此基础上全面拉满：更大缓冲区与队列、busy polling、
# 低延迟发送、快速失败重试、keepalive、端口范围、rp_filter 松散模式、
# tcp/udp_mem 阈值等，资源占用更高，适合不在乎占用的机器。
# 不动：MTU、网卡 offload；不装内核、不要求重启。所有上限类参数只升不降，
# 当前值已高于目标时保持当前值。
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
PATH="$PATH:/usr/sbin:/sbin"

VERSION="1.3.0"
MODE="check"
PROFILE="standard"
ASSUME_YES=0
FORCE=0

CONF_FILE="${NETTUNE_SYSCTL_CONF:-/etc/sysctl.d/99-nettune.conf}"
STATE_FILE="${NETTUNE_STATE_FILE:-/etc/nettune.state}"
MEMINFO_FILE="${NETTUNE_MEMINFO:-/proc/meminfo}"
SWAPFILE="${NETTUNE_SWAPFILE:-/swapfile}"
FSTAB_FILE="${NETTUNE_FSTAB:-/etc/fstab}"
SWAPS_FILE="${NETTUNE_SWAPS_FILE:-/proc/swaps}"
SYSTEMD_DIR="${NETTUNE_SYSTEMD_DIR:-/etc/systemd/system}"

usage() {
    cat <<EOF
nettune $VERSION · VPS 网络调优（检测 / 应用 / 回滚）

用法:
  bash nettune.sh            只检测，报告当前值与建议值（默认，不修改）
  bash nettune.sh --apply    应用调优：备份原值后写入 $CONF_FILE
  bash nettune.sh --revert   回滚：按备份还原原值并删除配置文件
  --extreme                  极致档：全面拉满缓冲区/队列/低延迟参数，占用更高
                             （可与检测、--apply 组合；回滚不需要）
  --status                   查看是否已应用、应用的档位与备份状态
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
        --extreme) PROFILE="extreme" ;;
        --status) MODE="status" ;;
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
        ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}'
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
if [ "$PROFILE" = "extreme" ]; then
    if [ "$MEM_MB" -lt 700 ]; then
        BUF=33554432; QUEUE=8192; CONNTRACK=262144; TIER="极致档·小内存（<700MB）"
    elif [ "$MEM_MB" -lt 1536 ]; then
        BUF=67108864; QUEUE=16384; CONNTRACK=524288; TIER="极致档·1GB"
    elif [ "$MEM_MB" -lt 4096 ]; then
        BUF=134217728; QUEUE=16384; CONNTRACK=1048576; TIER="极致档·2-4GB"
    else
        BUF=268435456; QUEUE=32768; CONNTRACK=2097152; TIER="极致档·大内存（>4GB）"
    fi
else
    if [ "$MEM_MB" -lt 700 ]; then
        BUF=8388608; QUEUE=2048; CONNTRACK=65536; TIER="标准档·小内存（<700MB）"
    elif [ "$MEM_MB" -lt 1536 ]; then
        BUF=16777216; QUEUE=4096; CONNTRACK=131072; TIER="标准档·1GB"
    elif [ "$MEM_MB" -lt 4096 ]; then
        BUF=33554432; QUEUE=4096; CONNTRACK=262144; TIER="标准档·2-4GB"
    else
        BUF=67108864; QUEUE=8192; CONNTRACK=524288; TIER="标准档·大内存（>4GB）"
    fi
fi

KEYS=()
TARGETS=()
NOTES=()
add_param() { KEYS+=("$1"); TARGETS+=("$2"); NOTES+=("$3"); }
# 上限类参数只升不降：当前值更高时以当前值为目标
add_floor() {
    local cur
    cur=$(cur_value "$1")
    case "$cur" in
        ''|*[!0-9]*) add_param "$1" "$2" "$3" ;;
        *) if [ "$cur" -gt "$2" ]; then add_param "$1" "$cur" "$3（当前已更高，保持）"; else add_param "$1" "$2" "$3"; fi ;;
    esac
}
# 可选参数：键不存在（旧内核/容器）就跳过，不报错
add_opt() { [ -n "$(cur_value "$1")" ] && add_param "$1" "$2" "$3"; }
add_opt_floor() { [ -n "$(cur_value "$1")" ] && add_floor "$1" "$2" "$3"; }

add_param "net.core.default_qdisc" "fq" "BBR 需要 fq 做 pacing，成对开"
add_param "net.ipv4.tcp_congestion_control" "bbr" "拥塞控制"
add_floor "net.core.rmem_max" "$BUF" "接收缓冲区上限，Hy2/QUIC 的 UDP 也吃这个"
add_floor "net.core.wmem_max" "$BUF" "发送缓冲区上限"
# tcp_rmem/tcp_wmem 三元组：最大值只升不降
buf_triple() {
    local cur_max
    cur_max=$(cur_value "$1" | awk '{print $3}')
    case "$cur_max" in ''|*[!0-9]*) cur_max=0 ;; esac
    if [ "$cur_max" -gt "$BUF" ]; then echo "$2 $3 $cur_max"; else echo "$2 $3 $BUF"; fi
}
if [ "$PROFILE" = "extreme" ]; then
    add_param "net.ipv4.tcp_rmem" "$(buf_triple net.ipv4.tcp_rmem 8192 262144)" "TCP 接收缓冲区（极致）"
    add_param "net.ipv4.tcp_wmem" "$(buf_triple net.ipv4.tcp_wmem 8192 262144)" "TCP 发送缓冲区（极致）"
    add_floor "net.core.rmem_default" "1048576" "默认接收缓冲，未设 SO_RCVBUF 的程序受益"
    add_floor "net.core.wmem_default" "1048576" "默认发送缓冲"
    add_floor "net.core.optmem_max" "131072" "套接字选项缓冲上限"
    add_floor "net.ipv4.udp_rmem_min" "16384" "UDP 接收缓冲下限"
    add_floor "net.ipv4.udp_wmem_min" "16384" "UDP 发送缓冲下限"
else
    add_param "net.ipv4.tcp_rmem" "$(buf_triple net.ipv4.tcp_rmem 4096 87380)" "TCP 接收缓冲区（长距离高带宽）"
    add_param "net.ipv4.tcp_wmem" "$(buf_triple net.ipv4.tcp_wmem 4096 65536)" "TCP 发送缓冲区"
    add_floor "net.ipv4.udp_rmem_min" "8192" "UDP 接收缓冲下限"
    add_floor "net.ipv4.udp_wmem_min" "8192" "UDP 发送缓冲下限"
fi
add_param "net.ipv4.tcp_fastopen" "3" "TCP Fast Open（客户端+服务端）"
add_param "net.ipv4.tcp_mtu_probing" "1" "MTU 黑洞探测，避免大包卡死"
add_param "net.ipv4.tcp_slow_start_after_idle" "0" "空闲后不重置拥塞窗口，利好长连接"
add_floor "net.core.somaxconn" "$QUEUE" "监听队列上限"
add_floor "net.core.netdev_max_backlog" "$QUEUE" "网卡接收队列上限"
add_floor "net.ipv4.tcp_max_syn_backlog" "$QUEUE" "SYN 队列上限"
# conntrack 只在模块已加载、键存在时才纳入
add_opt_floor "net.netfilter.nf_conntrack_max" "$CONNTRACK" "连接跟踪表上限（转发/NAT 时）"

if [ "$PROFILE" = "extreme" ]; then
    PAGES=$((MEM_MB * 256))   # 4KB 页数
    add_opt_floor "net.core.netdev_budget" "600" "NAPI 单轮收包预算（吃 CPU 换吞吐）"
    add_opt_floor "net.core.netdev_budget_usecs" "8000" "NAPI 单轮时间预算"
    add_opt "net.core.busy_read" "50" "busy polling 读等待（吃 CPU 换延迟）"
    add_opt "net.core.busy_poll" "50" "busy polling（吃 CPU 换延迟）"
    add_opt "net.ipv4.tcp_notsent_lowat" "16384" "限制发送队列积压，降低延迟"
    add_opt "net.ipv4.tcp_no_metrics_save" "1" "不缓存连接指标，线路变化时不被旧值拖累"
    add_opt "net.ipv4.tcp_syn_retries" "3" "SYN 重试次数，失败更快暴露"
    add_opt "net.ipv4.tcp_synack_retries" "3" "SYNACK 重试次数"
    add_opt "net.ipv4.tcp_retries2" "8" "数据重传上限，死连接更快释放"
    add_opt "net.ipv4.tcp_keepalive_time" "600" "keepalive 探测间隔（秒）"
    add_opt "net.ipv4.tcp_keepalive_intvl" "30" "keepalive 探测重试间隔"
    add_opt "net.ipv4.tcp_keepalive_probes" "5" "keepalive 探测次数"
    add_opt "net.ipv4.tcp_fin_timeout" "15" "FIN_WAIT_2 超时（秒）"
    add_opt "net.ipv4.tcp_tw_reuse" "1" "TIME_WAIT 套接字复用（出站）"
    add_opt_floor "net.ipv4.tcp_max_tw_buckets" "524288" "TIME_WAIT 桶上限"
    add_opt_floor "net.ipv4.tcp_max_orphans" "65536" "孤儿套接字上限"
    add_opt "net.ipv4.ip_local_port_range" "1024 65535" "本地端口范围拉满"
    add_opt "net.ipv4.conf.all.rp_filter" "2" "源地址校验松散模式，非对称路由不误杀"
    add_opt "net.ipv4.conf.default.rp_filter" "2" "同上（新网卡默认）"
    add_opt "net.ipv4.tcp_rfc1337" "1" "TIME_WAIT 抗 RST 注入"
    add_opt "net.ipv4.tcp_thin_linear_timeouts" "1" "瘦流线性超时，利好小包交互"
    add_opt "net.ipv4.tcp_thin_dupack" "1" "瘦流快速重传"
    add_opt "net.ipv4.tcp_early_retrans" "4" "早期重传"
    add_opt "net.ipv4.tcp_window_scaling" "1" "窗口缩放（大带宽时延积必需）"
    add_opt "net.ipv4.tcp_sack" "1" "选择性确认"
    add_opt "net.ipv4.tcp_moderate_rcvbuf" "1" "接收缓冲自动调节"
    add_opt "net.ipv4.tcp_ecn" "2" "ECN 只接受不主动发起，避开中间盒兼容问题"
    add_opt "net.ipv4.tcp_mem" "$((PAGES/4)) $((PAGES/2)) $((PAGES*3/4))" "TCP 全局内存阈值（页）"
    add_opt "net.ipv4.udp_mem" "$((PAGES/4)) $((PAGES/2)) $((PAGES*3/4))" "UDP 全局内存阈值（页）"
    add_opt_floor "fs.file-max" "2097152" "系统文件句柄上限"
    add_opt "net.netfilter.nf_conntrack_tcp_timeout_established" "86400" "conntrack 已建立连接超时（秒）"
    add_opt "net.netfilter.nf_conntrack_udp_timeout" "60" "conntrack UDP 超时（秒）"
    add_opt "net.netfilter.nf_conntrack_udp_timeout_stream" "180" "conntrack UDP 流超时（秒）"
    add_opt "vm.swappiness" "1" "尽量不用 swap，swap 只作防 OOM 兜底"
    add_opt_floor "net.core.dev_weight" "256" "NAPI 每设备收包权重"
fi

ALL_KEYS="net.core.default_qdisc net.ipv4.tcp_congestion_control net.core.rmem_max net.core.wmem_max net.core.rmem_default net.core.wmem_default net.core.optmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem net.ipv4.udp_rmem_min net.ipv4.udp_wmem_min net.ipv4.tcp_fastopen net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.core.somaxconn net.core.netdev_max_backlog net.ipv4.tcp_max_syn_backlog net.netfilter.nf_conntrack_max net.core.netdev_budget net.core.netdev_budget_usecs net.core.busy_read net.core.busy_poll net.ipv4.tcp_notsent_lowat net.ipv4.tcp_no_metrics_save net.ipv4.tcp_syn_retries net.ipv4.tcp_synack_retries net.ipv4.tcp_retries2 net.ipv4.tcp_keepalive_time net.ipv4.tcp_keepalive_intvl net.ipv4.tcp_keepalive_probes net.ipv4.tcp_fin_timeout net.ipv4.tcp_tw_reuse net.ipv4.tcp_max_tw_buckets net.ipv4.tcp_max_orphans net.ipv4.ip_local_port_range net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter net.ipv4.tcp_rfc1337 net.ipv4.tcp_thin_linear_timeouts net.ipv4.tcp_thin_dupack net.ipv4.tcp_early_retrans net.ipv4.tcp_window_scaling net.ipv4.tcp_sack net.ipv4.tcp_moderate_rcvbuf net.ipv4.tcp_ecn net.ipv4.tcp_mem net.ipv4.udp_mem fs.file-max net.netfilter.nf_conntrack_tcp_timeout_established net.netfilter.nf_conntrack_udp_timeout net.netfilter.nf_conntrack_udp_timeout_stream vm.swappiness net.core.dev_weight"

VIRT=$(detect_virt)
IFACE=$(default_iface)

qdisc_kind() {
    [ -n "$IFACE" ] || return
    command -v tc >/dev/null 2>&1 || return
    tc qdisc show dev "$IFACE" 2>/dev/null | head -n 1 | awk '{print $2}'
}

applied_profile() {
    [ -f "$STATE_FILE" ] || return
    awk -F '\t' '$1=="_profile"{print $2}' "$STATE_FILE" 2>/dev/null | tail -n 1
}

print_header() {
    echo "nettune $VERSION · VPS 网络调优"
    echo "=================================================="
    echo "内核: $(uname -r)   虚拟化: $VIRT   内存: ${MEM_MB}MB（$TIER）   CPU: $(nproc 2>/dev/null || echo ?) 核"
    [ -n "$IFACE" ] && echo "默认网卡: $IFACE（当前队列: $(qdisc_kind || echo 未知)）"
    if [ -f "$STATE_FILE" ]; then
        echo "已应用: $(applied_profile || echo 未知档位)（原值备份在 $STATE_FILE，可 --revert 回滚）"
    fi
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
    if [ "$PROFILE" = "extreme" ]; then
        if has_swap; then
            echo "  swap: 已有 $(($(swap_total_kb) / 1024))MB"
        else
            echo "  ⚠️  swap: 无，--apply --extreme 会自动添加 1GB swapfile 防 OOM"
        fi
    fi
    echo "--------------------------------------------------"
    if [ "$diff" -eq 0 ]; then
        echo "结论: 全部已是建议值，无需调优。"
    else
        echo "结论: $ok 项已达标，$diff 项可调。应用: bash nettune.sh --apply$([ "$PROFILE" = "extreme" ] && echo ' --extreme')"
    fi
}

confirm() {
    [ "$ASSUME_YES" -eq 1 ] && return 0
    local ans=""
    if (: </dev/tty) 2>/dev/null; then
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

# ---------- 极致档附加：swap 与代理服务限制 ----------
swap_total_kb() { awk '/^SwapTotal:/{v=$2} END{print v+0}' "$MEMINFO_FILE" 2>/dev/null || echo 0; }
has_swap() { awk 'NR>1{c++} END{exit !(c>0)}' "$SWAPS_FILE" 2>/dev/null; }

ensure_swap() {
    [ "$PROFILE" = "extreme" ] || return
    if has_swap; then
        echo "swap: 已有 $(($(swap_total_kb) / 1024))MB，不重复添加"
        return
    fi
    if [ -e "$SWAPFILE" ]; then
        echo "⚠️  swap: $SWAPFILE 已存在（未启用），为避免覆盖原有文件跳过自动创建"
        return
    fi
    local free_kb
    free_kb=$(df -Pk "$(dirname "$SWAPFILE")" 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$free_kb" ] && [ "$free_kb" -lt 1572864 ]; then
        echo "⚠️  swap: 磁盘剩余不足 1.5GB，跳过添加 swapfile"
        return
    fi
    # btrfs 需要先对空文件设 nodatacow（chattr +C），再填充
    if [ "$(stat -f -c %T "$(dirname "$SWAPFILE")" 2>/dev/null)" = "btrfs" ]; then
        : > "$SWAPFILE" 2>/dev/null || { echo "⚠️  swap: 创建 $SWAPFILE 失败，跳过"; return; }
        chmod 600 "$SWAPFILE"
        chattr +C "$SWAPFILE" 2>/dev/null
        dd if=/dev/zero of="$SWAPFILE" bs=1M count=1024 status=none 2>/dev/null \
            || { echo "⚠️  swap: 创建 $SWAPFILE 失败，跳过"; rm -f "$SWAPFILE"; return; }
    else
        if ! fallocate -l 1G "$SWAPFILE" 2>/dev/null; then
            dd if=/dev/zero of="$SWAPFILE" bs=1M count=1024 status=none 2>/dev/null \
                || { echo "⚠️  swap: 创建 $SWAPFILE 失败，跳过"; rm -f "$SWAPFILE"; return; }
        fi
        chmod 600 "$SWAPFILE"
    fi
    chmod 600 "$SWAPFILE" 2>/dev/null
    mkswap "$SWAPFILE" >/dev/null 2>&1
    if swapon "$SWAPFILE" 2>/dev/null; then
        grep -q "^$SWAPFILE " "$FSTAB_FILE" 2>/dev/null \
            || echo "$SWAPFILE none swap sw 0 0" >> "$FSTAB_FILE"
        grep -q '^_swapfile	' "$STATE_FILE" 2>/dev/null \
            || printf '_swapfile\t%s\n' "$SWAPFILE" >> "$STATE_FILE"
        echo "swap: 已添加 1GB swapfile（$SWAPFILE，重启自动挂载，--revert 会移除）"
    else
        echo "⚠️  swap: swapon 失败（文件系统不支持等），已清理"
        rm -f "$SWAPFILE"
    fi
}

PROXY_SERVICES="x-ui xray hysteria-server hysteria sing-box"
apply_proxy_dropins() {
    [ "$PROFILE" = "extreme" ] || return
    command -v systemctl >/dev/null 2>&1 || return
    local svc dir changed=0
    for svc in $PROXY_SERVICES; do
        systemctl cat "$svc" >/dev/null 2>&1 || continue
        dir="$SYSTEMD_DIR/$svc.service.d"
        mkdir -p "$dir" 2>/dev/null || continue
        cat > "$dir/nettune.conf" <<EOF
# nettune $VERSION 生成，--revert 可移除
[Service]
LimitNOFILE=1048576
Nice=-5
EOF
        grep -q "^_dropin	$svc\$" "$STATE_FILE" 2>/dev/null \
            || printf '_dropin\t%s\n' "$svc" >> "$STATE_FILE"
        echo "代理服务 $svc: 已放宽文件句柄上限并提高优先级"
        changed=1
    done
    if [ "$changed" -eq 1 ]; then
        systemctl daemon-reload 2>/dev/null
        for svc in $PROXY_SERVICES; do
            if systemctl is-active --quiet "$svc" 2>/dev/null; then
                systemctl restart "$svc" 2>/dev/null \
                    && echo "代理服务 $svc: 已重启生效（连接短暂中断）" \
                    || echo "⚠️  代理服务 $svc 重启失败，下次重启时生效"
            fi
        done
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
    if [ "$(applied_profile)" = "extreme" ] && [ "$PROFILE" = "standard" ] && [ "$FORCE" -ne 1 ]; then
        echo "当前已应用极致档。直接应用标准档只会改配置文件，极致档的运行时参数仍会留着，两边不一致。"
        echo "想降档请先 --revert 回滚，再 --apply 标准档；确认要强行覆盖加 --force。"
        exit 1
    fi
    confirm "将应用${TIER}共 ${#KEYS[@]} 项：备份原值、写入 $CONF_FILE 并立即生效，继续？" || exit 0

    # 备份原值：已有键保留最初原值不覆盖，新出现的键（如先标准后极致）补记当前值
    local i
    if [ ! -f "$STATE_FILE" ]; then
        : > "$STATE_FILE" || { echo "无法写状态文件 $STATE_FILE" >&2; exit 1; }
        chmod 600 "$STATE_FILE" 2>/dev/null
        printf '_iface\t%s\n' "$IFACE" >> "$STATE_FILE"
        printf '_qdisc\t%s\n' "$(qdisc_kind)" >> "$STATE_FILE"
    fi
    local added=0
    for i in "${!KEYS[@]}"; do
        if ! grep -q "^${KEYS[$i]}	" "$STATE_FILE" 2>/dev/null; then
            printf '%s\t%s\n' "${KEYS[$i]}" "$(norm "$(cur_value "${KEYS[$i]}")")" >> "$STATE_FILE"
            added=$((added + 1))
        fi
    done
    grep -v '^_profile	' "$STATE_FILE" > "$STATE_FILE.tmp" 2>/dev/null && mv "$STATE_FILE.tmp" "$STATE_FILE"
    printf '_profile\t%s\n' "$PROFILE" >> "$STATE_FILE"
    chmod 600 "$STATE_FILE" 2>/dev/null
    echo "原值备份在 $STATE_FILE（本次新记 $added 项）"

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
        if [ "$PROFILE" = "extreme" ]; then
            tc qdisc replace dev "$IFACE" root fq limit 100000 flow_limit 1000 2>/dev/null \
                || tc qdisc replace dev "$IFACE" root fq 2>/dev/null
        else
            tc qdisc replace dev "$IFACE" root fq 2>/dev/null
        fi
        if [ "$(qdisc_kind)" = "fq" ]; then
            echo "网卡 $IFACE 队列已切换为 fq$([ "$PROFILE" = "extreme" ] && echo '（limit 100000）')"
        else
            echo "⚠️  网卡 $IFACE 队列切换失败，重启后会按 default_qdisc 生效"
        fi
    fi

    ensure_swap
    apply_proxy_dropins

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
    local restored=0 failed=0 key val iface="" qdisc="" swapfile="" dropins=""
    if [ -f "$STATE_FILE" ]; then
        while IFS="$(printf '\t')" read -r key val; do
            case "$key" in
                _iface) iface="$val" ;;
                _qdisc) qdisc="$val" ;;
                _profile) ;;
                _swapfile) swapfile="$val" ;;
                _dropin) dropins="$dropins $val" ;;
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
        # 移除 nettune 添加的 swapfile（只删自己建的）
        if [ -n "$swapfile" ]; then
            swapoff "$swapfile" 2>/dev/null
            rm -f "$swapfile"
            if [ -f "$FSTAB_FILE" ]; then
                awk -v sf="$swapfile" '$1 != sf' "$FSTAB_FILE" > "$FSTAB_FILE.nettune-tmp" 2>/dev/null \
                    && chmod --reference="$FSTAB_FILE" "$FSTAB_FILE.nettune-tmp" 2>/dev/null \
                    && mv "$FSTAB_FILE.nettune-tmp" "$FSTAB_FILE"
            fi
            echo "  ✅ 已移除 swapfile $swapfile"
        fi
        # 移除代理服务 drop-in
        if [ -n "$dropins" ]; then
            local svc
            for svc in $dropins; do
                rm -f "$SYSTEMD_DIR/$svc.service.d/nettune.conf"
                rmdir "$SYSTEMD_DIR/$svc.service.d" 2>/dev/null
                echo "  ✅ 已移除代理服务 $svc 的 nettune 限制放宽"
            done
            if command -v systemctl >/dev/null 2>&1; then
                systemctl daemon-reload 2>/dev/null
                for svc in $dropins; do
                    systemctl is-active --quiet "$svc" 2>/dev/null && systemctl restart "$svc" 2>/dev/null
                done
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

do_status() {
    print_header
    echo "swap: $(($(swap_total_kb) / 1024))MB"
    if [ -f "$STATE_FILE" ]; then
        echo "状态: 已应用（档位: $(applied_profile || echo 未知)），备份 $STATE_FILE 存在，可 --revert 回滚。"
        [ -f "$CONF_FILE" ] && echo "配置文件: $CONF_FILE（重启后仍生效）" || echo "⚠️  配置文件 $CONF_FILE 不存在，重启后调优会失效。"
    elif [ -f "$CONF_FILE" ]; then
        echo "状态: 有配置文件 $CONF_FILE 但无原值备份（可能手动放的），--revert 只能删配置、运行时参数需重启恢复。"
    else
        echo "状态: 未应用。检测: bash nettune.sh --extreme，应用: bash nettune.sh --apply --extreme"
    fi
}

case "$MODE" in
    check) do_check ;;
    apply) do_apply ;;
    revert) do_revert ;;
    status) do_status ;;
esac
