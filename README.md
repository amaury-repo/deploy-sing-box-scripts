---
title: sing-box 部署与巡检脚本（Debian 13）
summary: 单文件脚本 deploy-sing-box-debian13-ipv4-lisahost-sg.sh 在 Debian 13 (trixie) IPv4 VPS 上一次运行完成 sing-box 部署与部署后巡检；重复执行会先把 sing-box 升到官方源候选版，并重新生成节点凭据覆盖 /etc/sing-box/config.json 与 /root/mihomo-proxies.yaml。巡检存在失败项时以非零状态退出，不做客户端端到端连通性测试。
---

## wap.ac 双栈 (IPv4 + IPv6)

如需了解或购买 wap.ac 服务, 可使用此推广链接: <https://wap.ac/aff.php?aff=1126>.

在目标 VPS 上以 root 身份一键执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-dualstack-wap-sg.sh)
```

执行时会自动探测 sshd 当前端口并作为默认值, 直接回车沿用探测到的当前 sshd 端口, 也可输入别的端口 (1-65535, 不能与 443 或 50000-51000 冲突); 探测不到时需手动输入. 非交互环境可用 `export SSHD_PORT=<端口>` 指定, 未指定时使用探测结果. 脚本会按该端口写入 nftables 主机防火墙放行规则, 并在结尾打印 SSH 连接命令.

## LisaHost

如需了解或购买 LisaHost 服务，可使用此推广链接：<https://lisahost.com/aff.php?aff=17652>。优惠码: TS-CBP205DQJE

在目标 VPS 上以 root 身份一键执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13-ipv4-lisahost-sg.sh)
```

该命令会立即执行下载后的脚本。运行前请先在 GitHub 阅读脚本，确认代码与 VPS 状态符合预期；不要对未经审阅的远程脚本直接执行 `curl | bash`。

脚本完成后，服务器上的 `/root/mihomo-proxies.yaml` 含连接凭据，只应在可信环境中读取和传输。

默认开放所有端口与协议, 建议修改安全组设置并应用到实例, 参考下表只开放必要端口

| 规则方向 | 协议类型 | 端口范围 | 授权地址 | 备注 |
| --- | --- | --- | --- | --- |
| 入方向 | UDP | 50000-51000 | 0.0.0.0/0 | hy2-hop |
| 入方向 | UDP | 443 | 0.0.0.0/0 | hy2 |
| 入方向 | TCP | 443 | 0.0.0.0/0 | vless |
| 入方向 | TCP | 修改为实际的端口 | 0.0.0.0/0 | ssh |
| 出方向 | ALL | 1-65535 | 0.0.0.0/0 | ALLOW ALL OUT |
| 入方向 | ICMP | 1-65535 | 0.0.0.0/0 | ICMP |


