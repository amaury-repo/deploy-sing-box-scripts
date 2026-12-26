---
title: sing-box 部署与巡检脚本 (Debian 13)
summary: deploy-sing-box-debian13-ipv4-lisahost-sg.sh 与 deploy-sing-box-debian13-dualstack-wap-sg.sh 两个单文件脚本, 分别在 Debian 13 (trixie) VPS 上一次运行完成 sing-box 部署与部署后巡检; 重复执行会重新生成节点凭据并覆盖 /etc/sing-box/config.json 与 /root/mihomo-proxies.yaml; 巡检存在失败项时以非零状态退出, 不包含客户端端到端连通性测试.
---

运行前请先在 GitHub 阅读脚本, 确认代码与 VPS 状态符合预期; 不要对未经审阅的远程脚本直接执行 `curl | bash`.

## wap.ac 双栈 (IPv4 + IPv6)

如需了解或购买 wap.ac 服务, 可使用此推广链接: <https://wap.ac/aff.php?aff=1126>.

在目标 VPS 上以 root 身份一键执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-dualstack-wap-sg.sh)
```

操作介绍:
- 协议与端口: VLESS Reality (TCP 443) + Hysteria2 (UDP 443); Hysteria2 端口跳跃 UDP 50000-51000 (间隔 30 秒). 双栈同时监听 IPv4 + IPv6, 探测不到公网 IPv6 时按纯 IPv4 部署.
- 带宽: Hysteria2 服务端 up/down 800/800 Mbps; mihomo 客户端节点 up/down 40/80 Mbps.
- 客户端配置: 输出 `/root/mihomo-proxies.yaml` (权限 0600), 含 vless, hysteria2, hysteria2-hop 三个 IPv4 节点, 双栈时另加对应的 vless-v6, hysteria2-v6, hysteria2-hop-v6 节点; 文件含连接凭据, 只应在可信环境中读取和传输.
- SSH 端口与防火墙: 执行时自动探测 sshd 当前端口并作为默认值, 直接回车沿用探测到的当前 sshd 端口, 也可输入别的端口 (1-65535, 不能与 443 或 50000-51000 冲突); 探测不到时需手动输入. 非交互环境可用 `export SSHD_PORT=<端口>` 指定, 未指定时使用探测结果. 脚本会按该端口写入 nftables 主机防火墙放行规则, 并在结尾打印 SSH 连接命令.
- 系统与巡检: 自动配置 1G Swap 与 BBR/FQ (内核不支持 BBR 时跳过并告警); 部署完成后在同一次运行内自动巡检, 有失败项时非零退出, 不包含客户端端到端连通性测试. 重复执行会重新生成全部凭据并覆盖 `/etc/sing-box/config.json` 与 `/root/mihomo-proxies.yaml`, 旧客户端配置失效.

## LisaHost (IPv4)

如需了解或购买 LisaHost 服务, 可使用此推广链接: <https://lisahost.com/aff.php?aff=17652>. 优惠码: TS-CBP205DQJE

在目标 VPS 上以 root 身份一键执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-ipv4-lisahost-sg.sh)
```

操作介绍:
- 协议与端口: VLESS Reality (TCP 443) + Hysteria2 (UDP 443); Hysteria2 端口跳跃 UDP 50000-51000 (间隔 30 秒). 仅支持 IPv4.
- 带宽: Hysteria2 服务端 up/down 240/240 Mbps; mihomo 客户端节点 up/down 40/80 Mbps.
- 客户端配置: 输出 `/root/mihomo-proxies.yaml` (权限 0600), 含 vless, hysteria2, hysteria2-hop 三个节点; 文件含连接凭据, 只应在可信环境中读取和传输.
- SSH 端口与防火墙: 脚本不改动 SSH 端口与防火墙规则; 按下方安全组设置放行 TCP 443, UDP 443, UDP 50000-51000 及 SSH 端口.
- 系统与巡检: 自动配置 1G Swap 与 BBR/FQ (内核不支持 BBR 时跳过并告警); 部署完成后在同一次运行内自动巡检, 有失败项时非零退出, 不包含客户端端到端连通性测试. 重复执行会重新生成全部凭据并覆盖 `/etc/sing-box/config.json` 与 `/root/mihomo-proxies.yaml`, 旧客户端配置失效.

安全组设置: 默认开放所有端口与协议, 建议修改安全组设置并应用到实例, 只开放必要端口.

| 规则方向 | 协议类型 | 端口范围 | 授权地址 | 备注 |
| --- | --- | --- | --- | --- |
| 入方向 | UDP | 50000-51000 | 0.0.0.0/0 | hy2-hop |
| 入方向 | UDP | 443 | 0.0.0.0/0 | hy2 |
| 入方向 | TCP | 443 | 0.0.0.0/0 | vless |
| 入方向 | TCP | 修改为实际的端口 | 0.0.0.0/0 | ssh |
| 出方向 | ALL | 1-65535 | 0.0.0.0/0 | ALLOW ALL OUT |
| 入方向 | ICMP | 1-65535 | 0.0.0.0/0 | ICMP |
