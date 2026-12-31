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

## nettune.sh — 网络调优（极致档）

全面拉满缓冲区/队列/busy polling/低延迟参数（约 53 项），对 Reality（TCP）
与 Hy2（UDP）都有效，资源占用更高。无 swap 时自动添加 1GB swapfile 防 OOM，
并放宽 x-ui/xray/hysteria 等代理服务的文件句柄与优先级（不碰探针等其他服务）。
应用前备份原值，可一键回滚（swap 与服务放宽一并移除）；
不装内核、不改 MTU、不要求重启；容器环境默认拒绝应用。

极致调优（root，会先确认）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/nettune.sh | bash -s -- --apply --extreme
```

回滚到应用前（root，会先确认）：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/nettune.sh | bash -s -- --revert
```

只检测不修改：去掉 `--apply`；查是否已应用：加 `--status`；
标准档（占用更低）：`--apply` 不加 `--extreme`。

## legend.sh — SS / Reality 节点面板

SS / Reality 节点面板，用于不能安装 3x-ui、不能绑定域名的 VPS，节点链接直连 IP。Reality 使用 443 端口、SNI 为 aws.amazon.com。

在 VPS（root 用户）中执行：

```bash
curl -fsSL https://raw.githubusercontent.com/bsghr/vps-tools/main/legend.sh | bash
```

安装后随时输入 `legend` 打开管理菜单。
