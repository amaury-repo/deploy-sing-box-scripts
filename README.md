---
title: sing-box 部署与巡检脚本（Debian 13）
summary: 单文件脚本 deploy-sing-box-debian13-ipv4-lisahost-sg.sh 在 Debian 13 (trixie) IPv4 VPS 上一次运行完成 sing-box 部署与部署后巡检；重复执行会先把 sing-box 升到官方源候选版，并重新生成节点凭据覆盖 /etc/sing-box/config.json 与 /root/mihomo-proxies.yaml。巡检存在失败项时以非零状态退出，不做客户端端到端连通性测试。
---

# sing-box 部署与巡检脚本（Debian 13）

本项目提供一个可直接执行的 bash 脚本 [`deploy-sing-box-debian13-ipv4-lisahost-sg.sh`](./deploy-sing-box-debian13-ipv4-lisahost-sg.sh)，用于在 LisaHost 的 Debian 13 云主机上从零搭好一套 sing-box 服务端，并在同一次运行里完成部署后巡检。脚本覆盖环境校验、1G Swap、以非 root 用户运行 sing-box（能力集沿用官方 systemd 单元声明）、VLESS 与 Hysteria2 双协议入站、自签证书、nftables 端口跳跃，以及对配置、服务状态、端口监听、跳跃规则、网络参数、Swap、证书和防火墙的逐项检查。项目只针对 Debian 13（trixie）与 IPv4，不是通用一键安装，也不负责自动回滚。

## LisaHost

如需了解或购买 LisaHost 服务，可使用此推广链接：<https://lisahost.com/aff.php?aff=17652>。优惠码: TS-CBP205DQJE

## 快速开始

在目标 VPS 上下载脚本并以 root 身份执行（若普通用户有 sudo 权限，可用 `sudo -i` 切换到 root）：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-ipv4-lisahost-sg.sh)
```

该命令会立即执行下载后的脚本。运行前请先在 GitHub 阅读脚本，确认代码与 VPS 状态符合预期；不要对未经审阅的远程脚本直接执行 `curl | bash`。

脚本完成后，服务器上的 `/root/mihomo-proxies.yaml` 含连接凭据，只应在可信环境中读取和传输。

## 适用范围与部署前检查

脚本要求 Debian 13（trixie）、root 权限、IPv4，并要求 TCP/UDP 443 及 UDP 50000–51000 端口可用。系统判断只认 `ID=debian` 且版本为 13 或代号 trixie，其他发行版与旧版本直接报错停止。还需要能访问软件源和脚本依赖的外部服务。LisaHost 的套餐、镜像或网络配置可能不同；请先核对 VPS 实际条件。本仓库不承诺其他供应商或未验证 VPS 配置兼容。

部署前会检查：系统是否为 Debian 13、是否为 amd64 或 arm64 架构、systemd 是否在运行；内存是否不少于 512MB、根分区可用空间是否不少于 1024MB；apt 源是否指向 trixie（Debian 13 使用 deb822 格式的 `/etc/apt/sources.list.d/debian.sources`，脚本只校验、不改写现有源，发现 bookworm 指向或混入 Ubuntu 条目即停止）；本机 TCP 443、UDP 443 与 UDP 50000–51000 是否被其他进程占用；出口网卡能否与公网 IPv4 对上（网卡直接持有该地址，或为唯一默认 IPv4 出口，无法确认时停止）。依赖安装完成后，脚本再校验 `curl`、`nft`、`ip`、`tc`、`ss`、`sysctl`、`openssl` 是否可用，缺失即停止。

## 脚本的实际操作

脚本会安装依赖并添加 sing-box 官方 APT 软件源，执行 `apt-get update` 与 `apt-get install -y sing-box`；生成 VLESS Reality 与 Hysteria2 配置及随机认证信息，并生成 Hysteria2 自签名证书；写入 `/etc/sing-box/`、systemd 和 sysctl 配置，配置 nftables UDP 端口跳跃及相关服务；启用并启动 `sing-box` 与 `sing-box-hop`；生成 Mihomo 节点配置到 `/root/mihomo-proxies.yaml`，权限为 `0600`；最后在同一次运行内执行部署后巡检并输出汇总。具体行为以脚本代码为准。

- 服务以官方 `sing-box` 用户运行，由 systemd drop-in 设定；能力集沿用 sing-box 官方 systemd 单元的默认值，不额外声明；配置与私钥权限为 `0600`。
- 启动前校验配置权限与属主、证书与私钥匹配、Reality 私钥与 `short_id` 一致性、`sing-box check`，以及 systemd 生效用户为 `sing-box`、生效能力集与官方 systemd 单元默认值一致（且包含 `CAP_NET_BIND_SERVICE`）。
- 日志级别为 `info`，并写入 `/etc/systemd/journald.conf.d/99-sing-box.conf` 限制 `SystemMaxUse=200M`，失败时 `journalctl` 有内容可查。
- 端口跳跃由独立 nftables 表 `inet singbox_hy2hop` 与独立 `sing-box-hop` 单元实现，规则采用「先删后建」。
- 内核不支持 BBR 时跳过并告警；FQ 检查同时核对 `default_qdisc` 与出口网卡的实际队列。

这些操作会改变服务器状态，脚本没有自动回滚功能。若执行中断，应先查看错误输出与主机状态，不要删除现有规则。

## 重复执行的行为

脚本可以重复执行。开始时若 `sing-box` 或 `sing-box-hop` 正在运行，会先停止它们以释放 TCP/UDP 443 与 UDP 50000–51000，然后再继续；若执行中途失败，服务会保持停止状态，需要重新运行脚本或手工启动。

- sing-box 会执行 `apt-get update` 与 `apt-get install -y sing-box`，已安装版本升到官方源当时提供的候选版，不保证追平上游最新版本。
- UUID、Hysteria2 密码与混淆密码、Reality 密钥与 `short_id`、自签证书全部重新随机生成，并覆盖 `/etc/sing-box/config.json` 与 `/root/mihomo-proxies.yaml`；旧的客户端配置随之失效，需要重新导入。
- 端口固定为 TCP/UDP 443，跳跃范围固定为 UDP 50000–51000、间隔 30 秒，SNI 固定为 `www.apple.com` 与 `addons.mozilla.org`；公网 IPv4 每次重新探测。
- 脚本不生成单独的节点链接，只输出 `/root/mihomo-proxies.yaml`。

重复执行时已有的状态按以下方式处理：

- **Swap**：`/swapfile` 已启用时沿用现有 Swap，不重新创建；`/swapfile` 存在但当前未启用（例如被手工 `swapoff` 或 `/etc/fstab` 条目缺失）时，重新 `swapon` 并补齐 `/etc/fstab` 条目；机器上已有其他 Swap 时不新增 `/swapfile`，巡检把这一项记为警告。
- **端口跳跃表**：已存在的 `inet singbox_hy2hop` 表会先删除再按当前规则重建，避免多条 prerouting 规则叠加。
- **软件源与密钥**：已存在的 `sagernet.sources` 与 `/etc/apt/keyrings/sagernet.asc` 直接沿用，不重复写入。
- **系统用户与服务单元**：`sing-box` 用户已存在时沿用；systemd drop-in、`sing-box-hop` 单元、`/usr/local/sbin/sing-box-hop-up` 与 `sing-box-hop-down`、sysctl 与 journald 配置每次按脚本内容覆盖写入。
- **其他进程占用端口**：443 或 50000–51000 被 sing-box 之外的进程占用时，脚本在端口检查处停止。

## 部署后巡检

部署步骤结束后脚本会直接进入巡检阶段，逐项检查系统与软件源（Debian 13；apt 源检查与部署阶段同一套逻辑，扫描 `/etc/apt/sources.list` 及 `/etc/apt/sources.list.d/` 下的 `*.list`/`*.sources`，包含 trixie 即通过，仍指向 bookworm 或混入 Ubuntu 条目即失败）、`/etc/sing-box/config.json` 及若干预期值、`sing-box` 和 `sing-box-hop` 服务状态、TCP/UDP 443 监听、nftables 跳跃表与规则、BBR/FQ 和缓冲区参数、Swap 容量、Hysteria2 证书有效期和证书/私钥匹配，以及 nftables 防火墙状态，并在结尾输出通过、警告、失败计数。

存在失败项时脚本以非零状态退出；无失败项时以零状态退出（可能伴随警告）。

「防火墙」一节先读取 `systemctl is-enabled nftables`：未启用时按通过处理（开机不加载 `/etc/nftables.conf`，端口跳跃表由 `sing-box-hop` 重建）；已启用且 `/etc/nftables.conf` 含 `flush ruleset` 时给出警告，提示把端口跳跃规则并入 `/etc/nftables.conf`，或在重启后重载 `sing-box-hop`。

巡检只覆盖脚本所列项目，不执行客户端端到端连通性测试，不检查云厂商安全组。脚本不修改 nftables 防火墙规则或云安全组；请按实际网络要求自行核对放行 TCP 443、UDP 443、UDP 50000–51000。部署显示完成不代表客户端已验证连接成功。

## 凭据安全

脚本在 VPS 本地生成密钥和密码。生成的 `/root/mihomo-proxies.yaml` 含客户端连接凭据，不要提交到公开仓库或发送到不可信渠道。公开仓库只应包含脚本和文档，不应包含真实密码、私钥、令牌或个人服务器敏感信息。

## 安全组设置

默认开放所有端口与协议, 建议修改安全组设置并应用到实例, 参考下表只开放必要端口

| 规则方向 | 协议类型 | 端口范围 | 授权地址 | 备注 |
| --- | --- | --- | --- | --- |
| 入方向 | UDP | 50000-51000 | 0.0.0.0/0 | hy2-hop |
| 入方向 | UDP | 443 | 0.0.0.0/0 | hy2 |
| 入方向 | TCP | 443 | 0.0.0.0/0 | vless |
| 入方向 | TCP | 修改为实际的端口 | 0.0.0.0/0 | ssh |
| 出方向 | ALL | 1-65535 | 0.0.0.0/0 | ALLOW ALL OUT |
| 入方向 | ICMP | 1-65535 | 0.0.0.0/0 | ICMP |

## wap.ac 双栈 (IPv4 + IPv6)

如需了解或购买 wap.ac 新加坡 VPS, 可使用此推广链接: <https://wap.ac/aff.php?aff=1126>.

双栈脚本 [`deploy-sing-box-debian13-dualstack-wap-sg.sh`](./deploy-sing-box-debian13-dualstack-wap-sg.sh) 适配 wap.ac 新加坡 KVM, 支持 IPv4 + IPv6 双栈. 在目标 VPS 上以 root 身份一键执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-dualstack-wap-sg.sh)
```

执行时会自动探测 sshd 当前端口并作为默认值, 直接回车沿用探测到的当前 sshd 端口, 也可输入别的端口 (1-65535, 不能与 443 或 50000-51000 冲突); 探测不到时需手动输入. 非交互环境可用 `export SSHD_PORT=<端口>` 指定, 未指定时使用探测结果. 脚本会按该端口写入 nftables 主机防火墙放行规则, 并在结尾打印 SSH 连接命令.
