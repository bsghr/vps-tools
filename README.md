# VPS Tools

## vpscheck.sh — VPS 一键体检

硬件概况 + IP 质量（四家数据库国家判定、风险分、黑名单）+ 流媒体/AI 解锁粗测
（YouTube、Netflix、Disney+、Spotify、Prime Video、Max、ChatGPT、Claude、Gemini、
Muse），最后给一页直观汇总。

在 VPS 中执行（默认双栈全测，不安装、不留文件）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/vpscheck.sh | bash
```

全套（含发信端口、硬件跑分、网速）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/vpscheck.sh | bash -s -- --full
```

只查某个 IP 的信誉（在任何机器上跑都行）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/vpscheck.sh | bash -s -- --ip 1.2.3.4
```

更多选项见 `bash vpscheck.sh --help`，先看计划不真跑加 `--dry-run`。

## nettune.sh — 网络调优（检测 / 应用 / 回滚）

BBR+fq、TCP/UDP 缓冲区（按内存分档）、fastopen、mtu_probing、连接队列与
conntrack。默认只检测不修改；应用前备份原值，回滚可还原并删配置。
不装内核、不改 MTU、不要求重启；容器环境默认拒绝应用。
加 `--extreme` 为极致档：全面拉满缓冲区/队列/busy polling/低延迟参数，
资源占用更高（检测与应用都可加，回滚不需要）。

只检测（不修改）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/nettune.sh | bash
```

应用调优（root，会先确认）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/nettune.sh | bash -s -- --apply
```

回滚到应用前（root，会先确认）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/nettune.sh | bash -s -- --revert
```

## legend.sh — Shadowsocks 节点面板

Shadowsocks 节点面板（SS-only），用于不能安装 3x-ui、不能绑定域名的 VPS，节点链接直连 IP。

在 VPS（root 用户）中执行：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/legend.sh | bash
```

安装后随时输入 `legend` 打开管理菜单。
