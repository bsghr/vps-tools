#!/usr/bin/env bash
# vpscheck.sh - VPS 一键体检：硬件 + IP 质量 + 流媒体/AI 解锁
#
# 安全与干净的保证（都可以自己看源码核对）：
#   1. 不安装任何软件，只用系统自带的 curl + 基础文本工具
#   2. 默认不写入任何文件；只有 --bench 磁盘测速会写一个 256MB 临时文件，
#      测完立即删除（中断也会删）
#   3. 不上传报告，没有在线分享链接；结果只显示在你的终端
#   4. 所有请求强制 HTTPS + 校验证书；忽略 ~/.curlrc 和环境变量里的代理设置
#   5. 不需要 root，不改任何系统配置，不启动后台进程
#   6. 会联系的第三方全部列在下面，--dry-run 可以先看计划再决定跑不跑
#
# 默认联系的第三方（把你的出口 IP 发给它们查询，这是 IP 检测的固有行为）：
#   www.cloudflare.com   测出口 IP 与判定国家（失败时用 api.ipify.org 兜底）
#   api.ipquery.io       国家/ASN + VPN/代理/Tor/机房标记 + 风险分
#   ipapi.co / ipinfo.io / ipwho.is   国家/城市/ASN 对照
#   dns.google           查 DNSBL 黑名单（查询的是反转后的 IP）
#   解锁粗测: youtube.com / netflix.com / disneyplus.com / spotify.com /
#             primevideo.com / hbomax.com / chatgpt.com / claude.ai /
#             gemini.google.com / instagram.com / muse.ai
# 可选模块才会联系：
#   各邮局 25 端口       --mail 时只做 TCP 连通测试，不发信
#   speed.cloudflare.com --speed 时下载/上传各 25MB 测网速
#
# 用法见 --help。仓库: https://github.com/bsghr/vps-tools

set -u

VERSION="2.0.1"
FAMILY=4
BOTH=1
TARGET_IP=""
DO_UNLOCK=1
DO_DNSBL=1
DO_MAIL=0
DO_HARDWARE=1
DO_BENCH=0
DO_SPEED=0
FULL_IP=0
DRY=0
IFACE=""
PROXY=""
BROWSER_UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

usage() {
    cat <<'EOF'
用法: vpscheck.sh [选项]

默认体检本机：硬件概况 + IPv4/IPv6 双栈 IP 质量 + 黑名单 + 流媒体/AI 解锁，
最后给一页直观汇总。没有 IPv6 的机器会自动跳过 IPv6。

选项:
  -4              只测 IPv4 出口
  -6              只测 IPv6 出口
  --both          IPv4、IPv6 双栈都测（默认）
  --quick         快速模式：只测 IPv4，跳过黑名单
  --full          全套：双栈 + 黑名单 + 邮局 25 端口 + 硬件跑分 + 网速
  --bench         额外跑分：CPU 加密速度 + 磁盘读写（写 256MB 临时文件后删除）
  --speed         额外测网速：Cloudflare 下载/上传各 25MB（消耗约 50MB 流量/栈）
  --ip <地址>     只查询指定 IP 的信誉（不测硬件/解锁，因为那测的是本机）
  --no-unlock     跳过流媒体/AI 解锁粗测
  --no-hardware   跳过硬件概况
  --dnsbl         查 DNSBL 黑名单（默认开，仅 IPv4，经 dns.google 的 DoH 查询）
  --no-dnsbl      不查黑名单
  --mail          测各邮局 25 端口 TCP 连通（不发信；全被阻断说明商家封了发信）
  --all           解锁 + 黑名单 + 邮局全开
  --full-ip       报告中显示完整 IP（默认打码，方便截图）
  -i <网卡>       指定出口网卡，如 -i eth0
  -x <代理>       经代理检测，如 -x socks5h://127.0.0.1:1080（测节点的解锁）
  --dry-run       只打印将要联系的第三方和模块，不发任何请求
  -h, --help      显示本帮助

一条命令跑（在 VPS 上）:
  curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/vpscheck.sh | bash
  curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/vpscheck.sh | bash -s -- --full

不落盘跑法（在你的 Mac 上执行，脚本不留在 VPS 上）:
  ssh user@vps 'bash -s -- --both' < vpscheck.sh
EOF
}

# ---------- 参数解析 ----------
while [ $# -gt 0 ]; do
    case "$1" in
        -4) FAMILY=4; BOTH=0 ;;
        -6) FAMILY=6; BOTH=0 ;;
        --both) BOTH=1 ;;
        --quick) FAMILY=4; BOTH=0; DO_DNSBL=0 ;;
        --full) BOTH=1; DO_UNLOCK=1; DO_DNSBL=1; DO_MAIL=1; DO_BENCH=1; DO_SPEED=1 ;;
        --bench) DO_BENCH=1 ;;
        --speed) DO_SPEED=1 ;;
        --ip)
            shift
            [ $# -gt 0 ] || { echo "--ip 后面要跟 IP 地址" >&2; exit 2; }
            TARGET_IP="$1" ;;
        --no-unlock) DO_UNLOCK=0 ;;
        --no-hardware) DO_HARDWARE=0 ;;
        --dnsbl) DO_DNSBL=1 ;;
        --no-dnsbl) DO_DNSBL=0 ;;
        --mail) DO_MAIL=1 ;;
        --all) DO_UNLOCK=1; DO_DNSBL=1; DO_MAIL=1 ;;
        --full-ip) FULL_IP=1 ;;
        --dry-run) DRY=1 ;;
        -i)
            shift
            [ $# -gt 0 ] || { echo "-i 后面要跟网卡名" >&2; exit 2; }
            IFACE="$1" ;;
        -x)
            shift
            [ $# -gt 0 ] || { echo "-x 后面要跟代理地址" >&2; exit 2; }
            PROXY="$1" ;;
        -h|--help) usage; exit 0 ;;
        *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

# ---------- IP 格式校验（同时防止把奇怪字符拼进 URL） ----------
valid_ipv4() {
    local ip="$1" IFS=. part
    # shellcheck disable=SC2086
    set -- $ip
    [ $# -eq 4 ] || return 1
    for part in "$@"; do
        case "$part" in
            ''|*[!0-9]*) return 1 ;;
        esac
        [ "$part" -le 255 ] 2>/dev/null || return 1
    done
    return 0
}

valid_ipv6() {
    case "$1" in
        *[!0-9a-fA-F:]*) return 1 ;;
        *:*) return 0 ;;
        *) return 1 ;;
    esac
}

TARGET_FAMILY=4
if [ -n "$TARGET_IP" ]; then
    if valid_ipv4 "$TARGET_IP"; then
        TARGET_FAMILY=4
    elif valid_ipv6 "$TARGET_IP"; then
        TARGET_FAMILY=6
    else
        echo "IP 地址格式不对: $TARGET_IP" >&2
        exit 2
    fi
fi

# ---------- dry-run：只看计划，不发请求 ----------
if [ "$DRY" -eq 1 ]; then
    echo "vpscheck $VERSION 计划（dry-run，未发任何请求）"
    if [ -n "$TARGET_IP" ]; then
        echo "目标: 指定 IP $TARGET_IP（只查信誉，不测硬件/解锁/邮局）"
    elif [ "$BOTH" -eq 1 ]; then
        echo "目标: 本机硬件 + IPv4/IPv6 双栈出口"
    else
        echo "目标: 本机硬件 + IPv$FAMILY 出口"
    fi
    echo "将联系: api.ipquery.io, ipapi.co, ipinfo.io, ipwho.is"
    [ -z "$TARGET_IP" ] && echo "出口探测: www.cloudflare.com（兜底 api.ipify.org）"
    if [ "$DO_UNLOCK" -eq 1 ] && [ -z "$TARGET_IP" ]; then
        echo "解锁粗测: YouTube, Netflix, Disney+, Spotify, Prime Video, Max,"
        echo "          ChatGPT, Claude, Gemini, Instagram(Meta网页判定), Muse"
    fi
    [ "$DO_DNSBL" -eq 1 ] && echo "黑名单: 经 dns.google DoH 查 4 个 DNSBL"
    if [ "$DO_MAIL" -eq 1 ] && [ -z "$TARGET_IP" ]; then
        echo "邮局: 对 5 个邮局服务器做 25 端口 TCP 连通测试（不发信）"
    fi
    [ "$DO_BENCH" -eq 1 ] && echo "跑分: CPU 加密 + 磁盘 256MB 临时文件读写（测完删除）"
    [ "$DO_SPEED" -eq 1 ] && echo "网速: speed.cloudflare.com 下载/上传各 25MB"
    echo "默认不写文件、不安装软件、不上传报告。"
    exit 0
fi

command -v curl >/dev/null 2>&1 || {
    echo "需要 curl，但系统里没有。本脚本不会替你安装，请自行决定。" >&2
    exit 2
}

# curl 基础参数：--disable 忽略 ~/.curlrc；--proto 强制 HTTPS；
# 默认 --noproxy '*' 忽略环境变量代理，保证测的是真实出口。
CURL_BASE=(curl --disable --silent --proto '=https'
           --connect-timeout 5 --max-time 12
           -A "vpscheck/$VERSION")
if [ -n "$PROXY" ]; then
    CURL_BASE+=(--proxy "$PROXY")
else
    CURL_BASE+=(--noproxy '*')
fi
[ -n "$IFACE" ] && CURL_BASE+=(--interface "$IFACE")

# fetch <族: 0=不限 4 6> <URL> [额外 curl 参数...]
fetch() {
    local fam="$1" url="$2"
    shift 2
    if [ "$fam" = "4" ] || [ "$fam" = "6" ]; then
        "${CURL_BASE[@]}" "-$fam" "$@" "$url"
    else
        "${CURL_BASE[@]}" "$@" "$url"
    fi
}

# ---------- 小工具 ----------
jstr() {
    printf '%s' "$1" | grep -o "\"$2\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" \
        | head -n 1 | sed 's/^[^:]*:[[:space:]]*"//; s/"$//'
}
jraw() {
    printf '%s' "$1" | grep -o "\"$2\"[[:space:]]*:[[:space:]]*[a-zA-Z0-9.]*" \
        | head -n 1 | sed 's/^[^:]*:[[:space:]]*//'
}
dash() { [ -n "$1" ] && printf '%s' "$1" || printf '%s' '-'; }
yesno() {
    case "$1" in
        true) printf '是' ;;
        false) printf '否' ;;
        *) printf '未知' ;;
    esac
}
mask_ip() {
    if [ "$FULL_IP" -eq 1 ]; then
        printf '%s' "$1"
    else
        case "$1" in
            *:*)
                printf '%s:…' "$(printf '%s' "$1" | cut -d: -f1-3)" ;;
            *)
                printf '%s.*' "$(printf '%s' "$1" | cut -d. -f1-3)" ;;
        esac
    fi
}
is_json_ok() {
    case "$1" in
        '{'*) ;;
        *) return 1 ;;
    esac
    printf '%s' "$1" | grep -q '"error"[[:space:]]*:[[:space:]]*true' && return 1
    printf '%s' "$1" | grep -q '"success"[[:space:]]*:[[:space:]]*false' && return 1
    return 0
}
country_name() {
    case "$1" in
        SG) echo "新加坡" ;; CN) echo "中国" ;; US) echo "美国" ;;
        GB) echo "英国" ;; JP) echo "日本" ;; HK) echo "香港" ;;
        TW) echo "台湾" ;; KR) echo "韩国" ;; DE) echo "德国" ;;
        NL) echo "荷兰" ;; FR) echo "法国" ;; AU) echo "澳大利亚" ;;
        CA) echo "加拿大" ;; IN) echo "印度" ;; MY) echo "马来西亚" ;;
        TH) echo "泰国" ;; VN) echo "越南" ;; PH) echo "菲律宾" ;;
        ID) echo "印度尼西亚" ;; RU) echo "俄罗斯" ;; TR) echo "土耳其" ;;
        AE) echo "阿联酋" ;; CH) echo "瑞士" ;; SE) echo "瑞典" ;;
        PL) echo "波兰" ;; ES) echo "西班牙" ;; IT) echo "意大利" ;;
        BR) echo "巴西" ;; MX) echo "墨西哥" ;; ZA) echo "南非" ;;
        *) echo "$1" ;;
    esac
}
# 人类可读容量: kb_to_human <KB>
kb_to_human() {
    awk -v kb="$1" 'BEGIN{
        if (kb >= 1048576) printf "%.1fGB", kb/1048576;
        else if (kb >= 1024) printf "%.0fMB", kb/1024;
        else printf "%dKB", kb
    }'
}

SUMMARY=()
WARNINGS=()

# ---------- 硬件概况 ----------
do_hardware() {
    echo "=================================================="
    echo "🖥  硬件概况"
    echo "--------------------------------------------------"
    local os kernel arch virt host tz up load
    os=$(sed -n 's/^PRETTY_NAME="\(.*\)"$/\1/p' /etc/os-release 2>/dev/null | head -n 1)
    kernel=$(uname -r 2>/dev/null); arch=$(uname -m 2>/dev/null)
    host=$(hostname 2>/dev/null)
    virt=""
    command -v systemd-detect-virt >/dev/null 2>&1 && virt=$(systemd-detect-virt 2>/dev/null)
    [ "$virt" = "none" ] && virt="物理机/未识别"
    tz=$(cat /etc/timezone 2>/dev/null)
    [ -z "$tz" ] && tz=$(date +%Z 2>/dev/null)
    echo "  系统:     $(dash "$os")  内核 $kernel  架构 $arch"
    echo "  主机名:   $(dash "$host")    虚拟化: $(dash "$virt")    时区: $(dash "$tz")"
    if [ -r /proc/uptime ]; then
        up=$(awk '{d=int($1/86400); h=int($1%86400/3600); m=int($1%3600/60);
                   if (d>0) printf "%d天%d小时", d, h; else printf "%d小时%d分", h, m}' /proc/uptime)
        load=$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null)
        echo "  已运行:   $up    负载(1/5/15分): $(dash "$load")"
    fi

    local cpu_model cores
    cpu_model=$(sed -n 's/^model name[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)
    [ -z "$cpu_model" ] && cpu_model=$(sed -n 's/^Model[[:space:]]*:[[:space:]]*//p' /proc/cpuinfo 2>/dev/null | head -n 1)
    cores=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)
    echo "  CPU:      $(dash "$cpu_model")  × ${cores:-?} 核"

    if [ -r /proc/meminfo ]; then
        local mem_total mem_avail swap_total
        mem_total=$(awk '/^MemTotal:/{print $2}' /proc/meminfo)
        mem_avail=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
        swap_total=$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)
        echo "  内存:     共 $(kb_to_human "${mem_total:-0}")，可用 $(kb_to_human "${mem_avail:-0}")，Swap $(kb_to_human "${swap_total:-0}")"
        if [ "${mem_total:-0}" -lt 1048576 ]; then
            WARNINGS+=("内存不足 1GB（共 $(kb_to_human "${mem_total:-0}")），装软件别贪多，容易内存不足被杀进程")
        fi
        if [ "${swap_total:-0}" -eq 0 ] && [ "${mem_total:-0}" -lt 2097152 ]; then
            WARNINGS+=("小内存且没有 Swap，内存吃满时没有缓冲")
        fi
        SUMMARY+=("硬件: ${cores:-?}核 CPU / 内存 $(kb_to_human "${mem_total:-0}")（可用 $(kb_to_human "${mem_avail:-0}")）")
    fi

    local df_line disk_size disk_avail disk_use
    df_line=$(df -kP / 2>/dev/null | tail -n 1)
    disk_size=$(printf '%s' "$df_line" | awk '{print $2}')
    disk_avail=$(printf '%s' "$df_line" | awk '{print $4}')
    disk_use=$(printf '%s' "$df_line" | awk '{print $5}')
    if [ -n "$disk_size" ]; then
        echo "  硬盘(/):  共 $(kb_to_human "$disk_size")，可用 $(kb_to_human "${disk_avail:-0}")，已用 ${disk_use:-?}"
        if [ "${disk_avail:-0}" -lt 2097152 ]; then
            WARNINGS+=("硬盘可用空间不足 2GB（剩 $(kb_to_human "${disk_avail:-0}")），注意清理日志和旧文件")
        fi
    fi

    local dns cc
    dns=$(awk '/^nameserver/{printf "%s ", $2}' /etc/resolv.conf 2>/dev/null)
    cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)
    echo "  DNS:      $(dash "$dns")"
    if [ "$cc" = "bbr" ]; then
        echo "  拥塞控制: bbr ✅（对代理/跨境连接友好）"
    else
        echo "  拥塞控制: $(dash "$cc")（不是 bbr，跨境速度可能吃亏）"
    fi
}

# ---------- 硬件跑分（--bench） ----------
do_bench() {
    echo "--------------------------------------------------"
    echo "🏁 硬件跑分（约 15 秒）"
    if command -v openssl >/dev/null 2>&1; then
        local line big
        line=$(openssl speed -seconds 3 -evp aes-256-gcm 2>/dev/null | grep '^AES-256-GCM' | tail -n 1)
        big=$(printf '%s' "$line" | awk '{print $NF}')
        if [ -n "$big" ]; then
            awk -v v="$big" 'BEGIN{printf "  CPU 加密(AES-256-GCM 大块): %.0f MB/s（代理加密性能参考）\n", v/1000}'
        else
            echo "  CPU 加密: openssl 测速无结果，跳过"
        fi
    else
        echo "  CPU 加密: 无 openssl，跳过"
    fi

    local tmp
    tmp=$(mktemp "${TMPDIR:-/tmp}/vpscheck-bench.XXXXXX" 2>/dev/null)
    if [ -z "$tmp" ] || [ ! -f "$tmp" ]; then
        echo "  磁盘: 无法创建临时文件，跳过"
        return
    fi
    # 中断也要删临时文件
    trap 'rm -f "$tmp"' INT TERM
    local w r
    w=$(dd if=/dev/zero of="$tmp" bs=1M count=256 oflag=direct conv=fdatasync 2>&1 | tail -n 1)
    case "$w" in
        *copied*) echo "  磁盘写入(256MB): $(printf '%s' "$w" | sed 's/.*copied, //')" ;;
        *) echo "  磁盘写入: 直写不受支持或失败（$w）" ;;
    esac
    r=$(dd if="$tmp" of=/dev/null bs=1M iflag=direct 2>&1 | tail -n 1)
    case "$r" in
        *copied*) echo "  磁盘读取(256MB): $(printf '%s' "$r" | sed 's/.*copied, //')（小文件可能带缓存，仅供参考）" ;;
        *) echo "  磁盘读取: 直读不受支持或失败" ;;
    esac
    rm -f "$tmp"
    trap - INT TERM
}

# ---------- 网速（--speed） ----------
do_speed() {
    local fam="$1" down up
    echo "  网速(Cloudflare，各 25MB):"
    down=$(fetch "$fam" "https://speed.cloudflare.com/__down?bytes=25000000" \
           -o /dev/null -w '%{speed_download}' --max-time 60)
    if [ -n "$down" ] && [ "$down" != "0" ]; then
        awk -v v="$down" 'BEGIN{printf "    下载: %.0f Mbps（%.1f MB/s）\n", v*8/1000000, v/1000000}'
    else
        echo "    下载: 测速失败"
    fi
    up=$(head -c 25000000 /dev/zero | fetch "$fam" "https://speed.cloudflare.com/__up" \
         -o /dev/null -w '%{speed_upload}' --max-time 60 --data-binary @-)
    if [ -n "$up" ] && [ "$up" != "0" ]; then
        awk -v v="$up" 'BEGIN{printf "    上传: %.0f Mbps（%.1f MB/s）\n", v*8/1000000, v/1000000}'
    else
        echo "    上传: 测速失败"
    fi
}

# ---------- 解锁粗测（只看接口响应，不保证账号能播） ----------
UNLOCK_OK=0; UNLOCK_BAD=0; UNLOCK_UNKNOWN=0; META_CODE=""

# probe <族> <URL> 输出 "HTTP码 最终URL"
probe() {
    local fam="$1" url="$2"
    [ -n "$PROXY" ] && fam=0
    fetch "$fam" "$url" -L --max-redirs 5 -A "$BROWSER_UA" \
        -H 'Accept-Language: en-US,en;q=0.9' \
        -o /dev/null -w '%{http_code} %{url_effective}' --max-time 15
}
# body <族> <URL> <最大字节>
body() {
    local fam="$1" url="$2" max="$3"
    [ -n "$PROXY" ] && fam=0
    fetch "$fam" "$url" -L --max-redirs 5 -A "$BROWSER_UA" \
        -H 'Accept-Language: en-US,en;q=0.9' --max-time 15 | head -c "$max"
}
trace_loc() {
    local fam="$1" host="$2"
    [ -n "$PROXY" ] && fam=0
    fetch "$fam" "https://$host/cdn-cgi/trace" | sed -n 's/^loc=//p' | head -n 1
}
ok()   { echo "    ✅ $1"; UNLOCK_OK=$((UNLOCK_OK + 1)); }
bad()  { echo "    ❌ $1"; UNLOCK_BAD=$((UNLOCK_BAD + 1)); }
warn() { echo "    ⚠️  $1"; UNLOCK_UNKNOWN=$((UNLOCK_UNKNOWN + 1)); }
unk()  { echo "    ❓ $1"; UNLOCK_UNKNOWN=$((UNLOCK_UNKNOWN + 1)); }

do_unlock() {
    local fam="$1" b gl p code final cc loc
    UNLOCK_OK=0; UNLOCK_BAD=0; UNLOCK_UNKNOWN=0; META_CODE=""
    echo "  🔓 流媒体 / AI 解锁粗测（未登录判断，不保证账号实际能播）:"

    # YouTube 判定地区
    b=$(body "$fam" "https://www.youtube.com/" 524288)
    gl=$(printf '%s' "$b" | grep -o '"gl":"[A-Z][A-Z]"' | head -n 1 | cut -d'"' -f4)
    [ -z "$gl" ] && gl=$(printf '%s' "$b" | grep -o '"countryCode":"[A-Z][A-Z]"' | head -n 1 | cut -d'"' -f4)
    if [ -n "$gl" ]; then
        ok "YouTube    判定地区: $gl $(country_name "$gl")"
    else
        unk "YouTube    未能提取判定地区（页面变化或被风控）"
    fi

    # Netflix 国家站 + 片页
    p=$(probe "$fam" "https://www.netflix.com/"); code=${p%% *}; final=${p#* }
    cc=$(printf '%s' "$final" | sed -n 's|https://www.netflix.com/\([a-z][a-z]\)/.*|\1|p' | tr 'a-z' 'A-Z')
    p=$(probe "$fam" "https://www.netflix.com/title/80018499"); code=${p%% *}
    if [ -n "$cc" ] && [ "$code" = "200" ]; then
        ok "Netflix    跳转到 $cc $(country_name "$cc") 站，片页可达"
    elif [ -n "$cc" ]; then
        warn "Netflix    跳转到 $cc $(country_name "$cc") 站，但片页 HTTP $code，播放可能不稳"
    elif [ "$code" = "200" ]; then
        ok "Netflix    片页可达（未识别国家站）"
    else
        unk "Netflix    无法判断（片页 HTTP ${code:-无响应}）"
    fi

    # Disney+
    p=$(probe "$fam" "https://www.disneyplus.com/"); code=${p%% *}; final=${p#* }
    case "$final" in
        *preview*|*unsupported*) bad "Disney+    可能未解锁（跳转到预览/不支持页）" ;;
        *)
            case "$code" in
                200) ok "Disney+    可达" ;;
                403) bad "Disney+    可能未解锁（HTTP 403）" ;;
                *) unk "Disney+    无法判断（HTTP ${code:-无响应}）" ;;
            esac ;;
    esac

    # Spotify / Prime Video / Max 首页可达性
    p=$(probe "$fam" "https://open.spotify.com/"); code=${p%% *}
    [ "$code" = "200" ] && ok "Spotify    可达" || unk "Spotify    无法判断（HTTP ${code:-无响应}）"
    p=$(probe "$fam" "https://www.primevideo.com/"); code=${p%% *}
    [ "$code" = "200" ] && ok "Prime Video 可达（首页可达不等于片库解锁）" || unk "Prime Video 无法判断（HTTP ${code:-无响应}）"
    p=$(probe "$fam" "https://www.hbomax.com/"); code=${p%% *}
    [ "$code" = "200" ] && ok "Max        可达（首页可达不等于片库解锁）" || unk "Max        无法判断（HTTP ${code:-无响应}）"

    # ChatGPT
    loc=$(trace_loc "$fam" "chatgpt.com")
    b=$(body "$fam" "https://chatgpt.com/" 131072)
    case "$b" in
        *unsupported_country*|*"not available in your country"*)
            bad "ChatGPT    不支持当前地区（Cloudflare 判定 ${loc:-未知}）" ;;
        *__NEXT_DATA__*|*ChatGPT*)
            ok "ChatGPT    可达，未见地区拦截（Cloudflare 判定 ${loc:-未知} $(country_name "${loc:-}")）" ;;
        *)
            unk "ChatGPT    无法判断，可能被风控挑战（Cloudflare 判定 ${loc:-未知}）" ;;
    esac

    # Claude
    loc=$(trace_loc "$fam" "claude.ai")
    p=$(probe "$fam" "https://claude.ai/"); code=${p%% *}
    case "$code" in
        200) ok "Claude     可达（Cloudflare 判定 ${loc:-未知} $(country_name "${loc:-}")）" ;;
        403) unk "Claude     HTTP 403，多为机器人挑战，判不了地区（Cloudflare 判定 ${loc:-未知}）" ;;
        *) unk "Claude     无法判断（HTTP ${code:-无响应}）" ;;
    esac

    # Gemini
    p=$(probe "$fam" "https://gemini.google.com/"); code=${p%% *}; final=${p#* }
    case "$final" in
        *unsupported*) bad "Gemini     不支持当前地区" ;;
        *)
            [ "$code" = "200" ] && ok "Gemini     可达，未见地区拦截" \
                || unk "Gemini     无法判断（HTTP ${code:-无响应}）" ;;
    esac

    # Instagram 未登录首页的 country_code = Meta 网页判定，仅供参考：
    # 实测出现过网页判定 CN、账号登录定位却是日本的情况，两者可能不一致，
    # 不能凭这一项单独定送中，重要账号以实际登录定位为准。
    b=$(body "$fam" "https://www.instagram.com/" 1048576)
    META_CODE=$(printf '%s' "$b" | grep -o '"country_code":"[A-Z][A-Z]"' | head -n 1 | cut -d'"' -f4)
    if [ "$META_CODE" = "CN" ]; then
        warn "Instagram  Meta 网页判定: CN 中国（未登录 country_code，仅供参考，可能与账号登录定位不一致，以实测登录为准）"
    elif [ -n "$META_CODE" ]; then
        ok "Instagram  Meta 网页判定: $META_CODE $(country_name "$META_CODE")"
    else
        unk "Instagram  未能提取 Meta 网页判定（页面变化或被风控）"
    fi

    # Muse 可达性（页面不暴露地区，Meta 网页判定只作参考）
    p=$(probe "$fam" "https://muse.ai/"); code=${p%% *}
    if [ "$code" = "200" ]; then
        if [ "$META_CODE" = "CN" ]; then
            warn "Muse       首页可达，但 Meta 网页判定为 CN（仅供参考，地区资格以实测为准）"
        else
            ok "Muse       首页可达（地区以实测为准）"
        fi
    else
        unk "Muse       无法判断（HTTP ${code:-无响应}）"
    fi
}

# ---------- DNSBL 黑名单（经 DoH，不用 dig） ----------
DNSBL_LISTED=0
do_dnsbl() {
    local ip="$1" reversed zone resp ans data status
    DNSBL_LISTED=0
    reversed=$(printf '%s' "$ip" | awk -F. '{print $4"."$3"."$2"."$1}')
    echo "  🚫 黑名单检查（上过黑名单的 IP 容易被网站风控）:"
    for zone in zen.spamhaus.org bl.spamcop.net b.barracudacentral.org psbl.surriel.com; do
        resp=$(fetch 0 "https://dns.google/resolve?name=$reversed.$zone&type=A" \
               -H 'accept: application/dns-json')
        case "$resp" in
            *'"Answer"'*) ans=${resp#*'"Answer"'} ;;
            *) ans="" ;;
        esac
        data=$(jstr "$ans" data)
        status=$(jraw "$resp" Status)
        case "$data" in
            127.255.255.*)
                echo "    ❓ $zone  查询被拒（公共解析器限制），无法判断" ;;
            127.*)
                echo "    ❌ $zone  已列入黑名单（$data）"
                DNSBL_LISTED=$((DNSBL_LISTED + 1)) ;;
            '')
                if [ "$status" = "3" ]; then
                    echo "    ✅ $zone  未列入"
                else
                    echo "    ❓ $zone  无法判断（DoH Status=${status:-无响应}）"
                fi ;;
            *)
                echo "    ❓ $zone  无法判断（返回 $data）" ;;
        esac
    done
}

# ---------- 邮局 25 端口连通（只连 TCP，不发信） ----------
do_mail() {
    local host ok_n=0
    echo "=================================================="
    echo "📮 发信端口检查（25 端口，只连通不发信）"
    echo "--------------------------------------------------"
    if ! command -v timeout >/dev/null 2>&1; then
        echo "  跳过：系统无 timeout 命令，为避免长时间卡住不测"
        return
    fi
    for host in smtp.gmail.com smtp-mail.outlook.com smtp.mail.yahoo.com smtp.qq.com smtp.163.com; do
        if timeout 6 bash -c 'exec 3<>"/dev/tcp/$1/25"' _ "$host" 2>/dev/null; then
            echo "  ✅ $host  通"
            ok_n=$((ok_n + 1))
        else
            echo "  ❌ $host  不通/被阻断"
        fi
    done
    if [ "$ok_n" -eq 0 ]; then
        echo "  结论: 出站 25 端口全被阻断（商家封的），这台不能直接发邮件，作代理无影响"
        SUMMARY+=("发信: 25 端口全被阻断，不能直接发邮件（作代理无影响）")
    else
        SUMMARY+=("发信: 25 端口可通 $ok_n/5")
    fi
}

# ---------- 出口 IP 探测 ----------
EGRESS_IP=""; CF_LOC=""; CF_COLO=""
get_egress() {
    local fam="$1" trace ip
    EGRESS_IP=""; CF_LOC=""; CF_COLO=""
    trace=$(fetch "$fam" "https://www.cloudflare.com/cdn-cgi/trace")
    ip=$(printf '%s\n' "$trace" | sed -n 's/^ip=//p' | head -n 1)
    if valid_ipv4 "$ip" || valid_ipv6 "$ip"; then
        EGRESS_IP="$ip"
        CF_LOC=$(printf '%s\n' "$trace" | sed -n 's/^loc=//p' | head -n 1)
        CF_COLO=$(printf '%s\n' "$trace" | sed -n 's/^colo=//p' | head -n 1)
        return 0
    fi
    if [ "$fam" = "6" ]; then
        ip=$(fetch 6 "https://api6.ipify.org")
    else
        ip=$(fetch 4 "https://api.ipify.org")
    fi
    ip=$(printf '%s' "$ip" | tr -d '[:space:]')
    if valid_ipv4 "$ip" || valid_ipv6 "$ip"; then
        EGRESS_IP="$ip"
        return 0
    fi
    return 1
}

# ---------- 单个 IP 的完整检测 ----------
check_one() {
    local ip="$1" fam="$2"
    local codes="" resp code name city region asn org
    local q_ok=0 q_vpn="" q_proxy="" q_tor="" q_dc="" q_mobile="" q_score=""

    echo "=================================================="
    if [ -n "$TARGET_IP" ]; then
        echo "🌐 指定 IP: $(mask_ip "$ip")（IPv$fam）"
    else
        echo "🌐 出口 IP: $(mask_ip "$ip")（IPv$fam）"
        [ -n "$CF_LOC" ] && echo "   Cloudflare 判定: $CF_LOC $(country_name "$CF_LOC")，接入点 ${CF_COLO:-未知}"
    fi
    echo "--------------------------------------------------"
    echo "  📍 四家数据库对照（国家判定是否一致是关键）:"

    resp=$(fetch 0 "https://api.ipquery.io/$ip")
    if is_json_ok "$resp"; then
        q_ok=1
        code=$(jstr "$resp" country_code); name=$(jstr "$resp" country)
        city=$(jstr "$resp" city); region=$(jstr "$resp" state)
        asn=$(jstr "$resp" asn); org=$(jstr "$resp" org)
        q_vpn=$(jraw "$resp" is_vpn); q_proxy=$(jraw "$resp" is_proxy)
        q_tor=$(jraw "$resp" is_tor); q_dc=$(jraw "$resp" is_datacenter)
        q_mobile=$(jraw "$resp" is_mobile); q_score=$(jraw "$resp" risk_score)
        echo "    [ipquery]  $(dash "$code") $(dash "$name") · $(dash "$region")/$(dash "$city") · $(dash "$asn") $(dash "$org")"
        case "$code" in [A-Z][A-Z]) codes="$codes $code" ;; esac
    else
        echo "    [ipquery]  查询失败（网络或限流）"
    fi

    resp=$(fetch 0 "https://ipapi.co/$ip/json/")
    if is_json_ok "$resp"; then
        code=$(jstr "$resp" country_code); name=$(jstr "$resp" country_name)
        city=$(jstr "$resp" city); region=$(jstr "$resp" region)
        asn=$(jstr "$resp" asn); org=$(jstr "$resp" org)
        echo "    [ipapi.co] $(dash "$code") $(dash "$name") · $(dash "$region")/$(dash "$city") · $(dash "$asn") $(dash "$org")"
        case "$code" in [A-Z][A-Z]) codes="$codes $code" ;; esac
    else
        echo "    [ipapi.co] 查询失败（网络或限流）"
    fi

    resp=$(fetch 0 "https://ipinfo.io/$ip/json")
    if is_json_ok "$resp"; then
        code=$(jstr "$resp" country)
        city=$(jstr "$resp" city); region=$(jstr "$resp" region)
        org=$(jstr "$resp" org)
        echo "    [ipinfo]   $(dash "$code") · $(dash "$region")/$(dash "$city") · $(dash "$org")"
        case "$code" in [A-Z][A-Z]) codes="$codes $code" ;; esac
    else
        echo "    [ipinfo]   查询失败（网络或限流）"
    fi

    resp=$(fetch 0 "https://ipwho.is/$ip")
    if is_json_ok "$resp"; then
        code=$(jstr "$resp" country_code); name=$(jstr "$resp" country)
        city=$(jstr "$resp" city); region=$(jstr "$resp" region)
        asn=$(jraw "$resp" asn); org=$(jstr "$resp" org)
        [ -n "$asn" ] && asn="AS$asn"
        echo "    [ipwho.is] $(dash "$code") $(dash "$name") · $(dash "$region")/$(dash "$city") · $(dash "$asn") $(dash "$org")"
        case "$code" in [A-Z][A-Z]) codes="$codes $code" ;; esac
    else
        echo "    [ipwho.is] 查询失败（网络或限流）"
    fi

    # 国家判定共识
    local total=0 best="" best_n=0 c n seen="" verdict=""
    for c in $codes; do total=$((total + 1)); done
    for c in $codes; do
        case " $seen " in *" $c "*) continue ;; esac
        seen="$seen $c"
        n=0
        for code in $codes; do [ "$code" = "$c" ] && n=$((n + 1)); done
        if [ "$n" -gt "$best_n" ]; then best="$c"; best_n="$n"; fi
    done
    if [ "$total" -eq 0 ]; then
        echo "  国家判定: ❓ 四家全部查询失败，无法判断"
        verdict="国家无法判断"
    elif [ "$best_n" -eq "$total" ]; then
        echo "  国家判定: ✅ 一致，$best $(country_name "$best")（$best_n/$total）"
        verdict="$best $(country_name "$best")（$best_n/$total 一致）"
    else
        echo "  国家判定: ⚠️  不一致，各家结果为:$codes（多数 $best $(country_name "$best")，$best_n/$total）"
        echo "            这种割裂常见于广播 IP 或数据库未更新，实际体验以目标服务判定为准"
        verdict="多数判 $best $(country_name "$best")（$best_n/$total，有割裂）"
    fi

    # 风险标记
    local risk_txt="风险未知"
    if [ "$q_ok" -eq 1 ]; then
        echo "  🛡  风险标记（ipquery 原始判定）:"
        echo "    机房 IP: $(yesno "$q_dc")   VPN: $(yesno "$q_vpn")   代理: $(yesno "$q_proxy")   Tor: $(yesno "$q_tor")   移动网络: $(yesno "$q_mobile")"
        echo "    风险分: $(dash "$q_score")/100（越低越干净；标记为「否」只表示未命中它的名单）"
        risk_txt="风险分 ${q_score:-?}/100"
        case "$q_score" in
            ''|*[!0-9]*) ;;
            *) [ "$q_score" -ge 50 ] && WARNINGS+=("IPv$fam 风险分偏高（$q_score/100），容易被网站风控") ;;
        esac
    fi

    if [ "$DO_UNLOCK" -eq 1 ] && [ -z "$TARGET_IP" ]; then
        do_unlock "$fam"
    fi
    if [ "$DO_SPEED" -eq 1 ] && [ -z "$TARGET_IP" ]; then
        do_speed "$fam"
    fi
    if [ "$DO_DNSBL" -eq 1 ]; then
        if [ "$fam" = "4" ]; then
            do_dnsbl "$ip"
            [ "$DNSBL_LISTED" -gt 0 ] && WARNINGS+=("IPv4 在 $DNSBL_LISTED 个黑名单里，容易被风控")
        else
            echo "  🚫 黑名单: IPv6 查询格式不同，跳过"
        fi
    fi

    # 汇总一行
    local line="IPv$fam $(mask_ip "$ip"): $verdict，$risk_txt"
    if [ "$DO_UNLOCK" -eq 1 ] && [ -z "$TARGET_IP" ]; then
        line="$line，解锁 ✅$UNLOCK_OK ❌$UNLOCK_BAD ❓$UNLOCK_UNKNOWN"
        [ -n "$META_CODE" ] && line="$line，Meta 网页判定 $META_CODE $(country_name "$META_CODE")"
        [ "$META_CODE" = "CN" ] && WARNINGS+=("IPv$fam 的 Meta 网页判定为 CN（仅供参考，可能与账号登录定位不一致，重要账号先实测登录定位）")
    fi
    SUMMARY+=("$line")
}

# ---------- 主流程 ----------
echo "vpscheck $VERSION · VPS 一键体检（不安装、不上传报告；--dry-run 可先看计划）"
if [ -n "$TARGET_IP" ]; then
    check_one "$TARGET_IP" "$TARGET_FAMILY"
else
    if [ "$DO_HARDWARE" -eq 1 ]; then
        do_hardware
        [ "$DO_BENCH" -eq 1 ] && do_bench
    fi
    families="$FAMILY"
    [ "$BOTH" -eq 1 ] && families="4 6"
    ok=0
    for fam in $families; do
        if get_egress "$fam"; then
            ok=1
            check_one "$EGRESS_IP" "$fam"
        else
            echo "=================================================="
            echo "ℹ️  IPv$fam 出口探测失败：这台机器可能没有 IPv$fam 出口，或出站 HTTPS 被挡，跳过"
        fi
    done
    if [ "$DO_MAIL" -eq 1 ]; then
        if [ -n "$PROXY" ] || [ -n "$IFACE" ]; then
            echo "邮局: 指定了代理/网卡时 TCP 直连测的不是同一出口，跳过"
        else
            do_mail
        fi
    fi
    [ "$ok" -eq 1 ] || exit 1
fi

echo "=================================================="
echo "📋 汇总"
echo "--------------------------------------------------"
for s in "${SUMMARY[@]}"; do
    echo "  • $s"
done
if [ "${#WARNINGS[@]}" -gt 0 ]; then
    echo "  ⚠️  注意:"
    for w in "${WARNINGS[@]}"; do
        echo "    - $w"
    done
else
    echo "  ✅ 没发现明显短板"
fi
echo "--------------------------------------------------"
echo "说明: 结果是第三方数据库与未登录接口的判定，与某个服务实际如何对待"
echo "这个 IP 可能不同，以实际使用体验为准。脚本未在机器上留下文件"
echo "（--bench 的临时文件已删除）。"
