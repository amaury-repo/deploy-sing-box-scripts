---
title: sing-box 部署与巡检脚本 (Debian 13)
summary: deploy-sing-box-debian13.sh 单文件脚本, 在 Debian 13 (trixie) VPS 上一次运行完成 sing-box 部署与部署后巡检; 脚本读取默认出口网卡判断有无公网 IPv6, 自动走双栈 (IPv4 + IPv6) 或纯 IPv4 分支; 自动配置 nftables 主机防火墙 (入站默认拒绝, 无需手动放行端口); 重复执行会沿用现有连接凭据 (config.json 缺失或损坏时才重新生成), 仅更新 sing-box 并重写配置与防火墙规则; 巡检存在失败项时以非零状态退出, 不包含客户端端到端连通性测试.
---

运行前请先在 GitHub 阅读脚本, 确认代码与 VPS 状态符合预期; 不要对未经审阅的远程脚本直接执行 `curl | bash`.

## 一键部署

在目标 VPS 上以 root 身份执行:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13.sh)
```

执行时会询问服务器实际带宽 (Mbps), 服务端 Hysteria2 带宽自动取输入值的 80%; 非交互环境改用环境变量 `HY2_BANDWIDTH` 指定实际带宽 (同样取 80%), 例如服务器实际 300 Mbps:

```bash
HY2_BANDWIDTH=300 bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13.sh)
```

操作介绍:
- 自动分支: 读取默认出口网卡上的全局 IPv6 地址判断有无公网 IPv6, 有就走双栈分支 (入站监听 `::`, 生成 `-v6` 节点), 没有就走纯 IPv4 分支 (入站监听 `0.0.0.0`, 只生成 IPv4 节点); 地址拿不到或不是公网单播时退化为纯 IPv4. 拿到地址后仍用 `curl -6` 补充校验出口, 失败只告警不改变分支.
- 协议与端口: VLESS Reality (TCP 443) + Hysteria2 (UDP 443); Hysteria2 端口跳跃 UDP 50000-51000 (间隔 30 秒).
- 带宽: 执行时交互询问服务器实际带宽 (Mbps, 一行, 上下行同值), 服务端 Hysteria2 up/down 自动取该值的 80% (向下取整, 如输入 300 则为 240/240); 输入非数字或小于 2 时重新询问; 非交互环境用环境变量 `HY2_BANDWIDTH` 指定实际带宽 (同样取 80%), 未设置时沿用已有 `/etc/sing-box/config.json` 中的服务端带宽, 都没有则退出. mihomo 客户端节点 up/down 40/80 Mbps.
- 客户端配置: 输出 `/root/mihomo-proxies.yaml` (权限 0600), 含 vless, hysteria2, hysteria2-hop 三个 IPv4 节点, 双栈时另加对应的 vless-v6, hysteria2-v6, hysteria2-hop-v6 节点; 文件含连接凭据, 只应在可信环境中读取和传输.
- SSH 端口与防火墙: 执行时自动探测 sshd 当前端口并作为默认值, 直接回车沿用探测到的当前 sshd 端口, 也可输入别的端口 (1-65535, 不能与 443 或 50000-51000 冲突); 探测不到时需手动输入. 非交互环境可用 `export SSHD_PORT=<端口>` 指定, 未指定时使用探测结果. 脚本会按该端口写入 nftables 主机防火墙 (inet singbox_fw, 入站默认拒绝, 放行 SSH 端口 / TCP 443 / UDP 443 / UDP 50000-51000) 并启用 nftables.service, 在结尾打印 SSH 连接命令; 已有的端口跳跃表 inet singbox_hy2hop 保持不动.
- 系统与巡检: 自动配置 BBR/FQ (内核不支持 BBR 时跳过并告警); 部署完成后在同一次运行内自动巡检, 有失败项时非零退出, 不包含客户端端到端连通性测试. 重复执行会沿用现有连接凭据与证书 (从 `/etc/sing-box/config.json` 读取, 缺失或字段损坏时才重新生成并提示客户端更新), 正常升级只更新 sing-box, 重写配置/systemd 单元/nftables 规则; `/root/mihomo-proxies.yaml` 内容不变时不改写, 客户端无需修改.

如需购买 VPS, 推广链接: wap.ac <https://wap.ac/aff.php?aff=1126>; LisaHost <https://lisahost.com/aff.php?aff=17652> (优惠码: TS-CBP205DQJE).
