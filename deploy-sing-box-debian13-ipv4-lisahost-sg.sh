#!/usr/bin/env bash
set -Eeuo pipefail

# 风格约定: 中文文案照常写, 标点统一用英文半角; bash 变量引用一律写成 ${VAR}

# ============================================================
# sing-box: VLESS Reality + Hysteria2 Port Hopping
# 部署 + 部署后巡检（一次运行完成），Debian 13 (trixie) / IPv4 only
# ============================================================

# ---------- 固定参数 ----------
VLESS_PORT=443
HY2_PORT=443

# Hysteria2 服务端最大带宽（Mbps）
HY2_UP_MBPS=240
HY2_DOWN_MBPS=240

# Mihomo 客户端默认带宽（Mbps）
CLIENT_UP_MBPS=40
CLIENT_DOWN_MBPS=80

VLESS_SNI="www.apple.com"
HY2_SNI="addons.mozilla.org"

HOP_START=50000
HOP_END=51000
HOP_INTERVAL=30

SWAP_SIZE="1G"

CONFIG_DIR="/etc/sing-box"
CERT_DIR="${CONFIG_DIR}/cert"
CLIENT_FILE="/root/mihomo-proxies.yaml"

log() {
    printf '\n========== %s ==========\n' "$*"
}

warn() {
    echo "警告: $*" >&2
}

die() {
    echo "错误: $*" >&2
    exit 1
}

trap 'rc=$?; echo "部署中断, 退出码: ${rc}" >&2' ERR

# ============================================================
# 1. 基础检查
# ============================================================

[[ ${EUID} -eq 0 ]] || die "请使用 root 执行"

[[ -r /etc/os-release ]] || die "无法识别系统"
. /etc/os-release

# 仅支持 Debian 13 (trixie)
[[ "${ID}" == "debian" ]] ||
    die "仅支持 Debian 13 (trixie), 当前为 ${PRETTY_NAME:-${ID} ${VERSION_ID}}"

[[ "${VERSION_ID}" == "13" || "${VERSION_CODENAME:-}" == "trixie" ]] ||
    die "仅支持 Debian 13 (trixie), 当前为 ${PRETTY_NAME:-${ID} ${VERSION_ID}}"

# 架构：官方源只提供 amd64 / arm64
ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
case "${ARCH}" in
    amd64 | arm64) ;;
    *) die "仅支持 amd64 / arm64 架构, 当前为 ${ARCH:-未知}" ;;
esac

# systemd 必须可用；nft / ip / tc 来自软件包，留到第 2 步安装后再校验
[[ -d /run/systemd/system ]] || die "未检测到运行中的 systemd"
command -v systemctl >/dev/null || die "缺少 systemctl"

# 内存与磁盘余量
MEM_MB="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
(( MEM_MB >= 512 )) || die "内存不足 512MB, 当前 ${MEM_MB}MB"

DISK_FREE_MB="$(df -Pm / 2>/dev/null | awk 'NR==2 {print $4}')"
[[ -n "${DISK_FREE_MB}" ]] || die "无法读取根分区剩余空间"
(( DISK_FREE_MB >= 1024 )) || die "根分区剩余空间不足 1024MB, 当前 ${DISK_FREE_MB}MB"

echo "系统: ${PRETTY_NAME:-Debian 13}  架构: ${ARCH}"
echo "内存: ${MEM_MB}MB  根分区可用: ${DISK_FREE_MB}MB"

# apt 源必须是 Debian 13 (trixie)，且不能混入 Ubuntu 条目；脚本不改写软件源
SOURCES_FILES=()

if [[ -f /etc/apt/sources.list ]]; then
    SOURCES_FILES+=("/etc/apt/sources.list")
fi

while IFS= read -r file; do
    SOURCES_FILES+=("${file}")
done < <(
    find /etc/apt/sources.list.d -maxdepth 1 -type f \
        \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | sort
)

(( ${#SOURCES_FILES[@]} > 0 )) || die "未找到任何 apt 源配置文件"

SOURCES_TEXT="$(cat "${SOURCES_FILES[@]}" 2>/dev/null)"

if grep -qiE 'ubuntu\.com|jammy|noble' <<< "${SOURCES_TEXT}"; then
    die "apt 源混有 Ubuntu 条目, 请先清理后再部署"
fi

if grep -qiE 'bookworm' <<< "${SOURCES_TEXT}"; then
    die "apt 源仍指向 bookworm, 请先改成 Debian 13 (trixie)"
fi

if ! grep -qiE 'trixie' <<< "${SOURCES_TEXT}"; then
    die "apt 源未指向 trixie, 请先改成 Debian 13 源"
fi

echo "apt 源已确认指向 trixie"


# ============================================================
# 2. 安装基础依赖
# ============================================================

log "安装基础依赖"

export DEBIAN_FRONTEND=noninteractive

# apt 源已在第 1 步校验指向 trixie，这里不重写源，只更新索引
apt-get update

apt-get install -y \
    curl \
    ca-certificates \
    openssl \
    nftables \
    iproute2 \
    procps

# Debian 13 最小化镜像默认没有 nftables / iproute2，装完再统一校验
for cmd in curl nft ip tc ss sysctl openssl; do
    command -v "${cmd}" >/dev/null ||
        die "依赖安装后仍缺少命令: ${cmd}"
done

# 安装 nftables 时会启动 nftables.service，可能加载 /etc/nftables.conf；
# 脚本仍然不改动任何防火墙规则，只在此提示
if systemctl is-active --quiet nftables 2>/dev/null; then
    warn "nftables.service 已随安装启动 (可能加载了 /etc/nftables.conf); 脚本不会修改现有防火墙规则"
fi


# ============================================================
# 3. 端口检查
# ============================================================

log "检查端口占用"

# 重复执行时先停掉本机已有的 sing-box 与端口跳跃服务，释放 443 与跳跃端口段，
# 后续按当前脚本重新安装、重新生成节点信息并覆盖配置
for svc in sing-box-hop sing-box; do
    if systemctl is-active --quiet "${svc}" 2>/dev/null; then
        echo "停止已运行的 ${svc}"
        systemctl stop "${svc}" || die "无法停止 ${svc}, 请人工确认后重试"
    fi
done

sleep 2

# 用 ss 查看监听端口: TCP 443 与 UDP 443 或 50000-51000 被其他进程占用时停止
if ! PORT_CHECK_OUT="$(
    ss -H -lntu |
    awk \
        -v vless="${VLESS_PORT}" \
        -v hy2="${HY2_PORT}" \
        -v hop_start="${HOP_START}" \
        -v hop_end="${HOP_END}" '
        BEGIN {
            vless += 0
            hy2 += 0
            hop_start += 0
            hop_end += 0
        }
        NF < 5 { next }
        {
            proto = $1
            local_addr = $5
            if (local_addr !~ /:[0-9]+$/) { next }
            port = local_addr
            sub(/^.*:/, "", port)
            port += 0
            if (proto == "tcp" && port == vless) {
                conflicts[++count] = $0
            } else if (proto == "udp" && (port == hy2 || (port >= hop_start && port <= hop_end))) {
                conflicts[++count] = $0
            }
        }
        END {
            if (count > 0) {
                print "发现端口占用:"
                for (i = 1; i <= count; i++) {
                    print conflicts[i]
                }
                exit 1
            }
            print "TCP " vless " 检查通过"
            print "UDP " hy2 " 检查通过"
            print "UDP " hop_start "-" hop_end " 检查通过"
        }'
)"; then
    printf '%s\n' "${PORT_CHECK_OUT}"
    exit 1
fi

printf '%s\n' "${PORT_CHECK_OUT}"

# ============================================================
# 4. 获取公网 IPv4 并确认出口网卡
# ============================================================

log "获取公网 IPv4"

PUBLIC_IP="$(
    curl -4fsS \
    --connect-timeout 5 \
    --max-time 10 \
    https://api.ipify.org || true
)"

if [[ -z "${PUBLIC_IP}" ]]; then
    read -rp "请输入 VPS 公网 IPv4:" PUBLIC_IP
fi

# 校验是否为公网 IPv4: 与原 ipaddress 校验等价, 要求 IPv4 且为公网地址
# 严格四段十进制, 每段 0-255 且不接受前导零; IPv6 与非法字符串直接拒绝
is_public_ipv4() {
    local ip="${1}"
    local o1 o2 o3 o4

    [[ "${ip}" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] ||
        return 1

    o1="${BASH_REMATCH[1]}"
    o2="${BASH_REMATCH[2]}"
    o3="${BASH_REMATCH[3]}"
    o4="${BASH_REMATCH[4]}"

    (( o1 <= 255 && o2 <= 255 && o3 <= 255 && o4 <= 255 )) || return 1

    # 非公网段 (对应 ipaddress.is_global 为 False): 0/8, 10/8, 100.64/10, 127/8,
    # 169.254/16, 172.16/12, 192.0.0.0/24 (除 .9 与 .10), 192.0.2/24, 192.168/16,
    # 198.18/15, 198.51.100/24, 203.0.113/24, 240/4
    if (( o1 == 0 ||
        o1 == 10 ||
        (o1 == 100 && o2 >= 64 && o2 <= 127) ||
        o1 == 127 ||
        (o1 == 169 && o2 == 254) ||
        (o1 == 172 && o2 >= 16 && o2 <= 31) ||
        (o1 == 192 && o2 == 0 && o3 == 0 && o4 != 9 && o4 != 10) ||
        (o1 == 192 && o2 == 0 && o3 == 2) ||
        (o1 == 192 && o2 == 168) ||
        (o1 == 198 && (o2 == 18 || o2 == 19)) ||
        (o1 == 198 && o2 == 51 && o3 == 100) ||
        (o1 == 203 && o2 == 0 && o3 == 113) ||
        o1 >= 240 )); then
        return 1
    fi

    return 0
}

if ! is_public_ipv4 "${PUBLIC_IP}"; then
    echo "公网 IPv4 无效"
    exit 1
fi

echo "公网 IPv4: ${PUBLIC_IP}"

# 出口网卡必须能和公网 IPv4 对上，确认不了就停止，避免写错 NAT 规则
IFACE="$(
    ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
)"

[[ -n "${IFACE}" ]] || die "无法识别 IPv4 出口网卡"
[[ "${IFACE}" =~ ^[A-Za-z0-9_.:-]+$ ]] || die "网卡名称不合法: ${IFACE}"

IFACE_ADDRS="$(
    ip -4 -o addr show dev "${IFACE}" 2>/dev/null |
    awk '{print $4}' |
    cut -d/ -f1 || true
)"

[[ -n "${IFACE_ADDRS}" ]] || die "网卡 ${IFACE} 上没有 IPv4 地址, 停止部署"

echo "出口网卡: ${IFACE} ($(tr '\n' ' ' <<< "${IFACE_ADDRS}"))"

if grep -qx "${PUBLIC_IP}" <<< "${IFACE_ADDRS}"; then
    echo "网卡 ${IFACE} 直接持有公网 IPv4 ${PUBLIC_IP}"
else
    DEFAULT_DEV="$(
        ip -4 route show default 2>/dev/null |
        awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
    )"

    V4_IFACES="$(
        ip -4 -o addr show scope global 2>/dev/null |
        awk '{print $2}' |
        sort -u |
        tr '\n' ' ' || true
    )"

    if [[ "${DEFAULT_DEV}" == "${IFACE}" ]] &&
        [[ "$(wc -w <<< "${V4_IFACES}")" == "1" ]]; then
        warn "网卡 ${IFACE} 使用 NAT 地址, 与公网 IPv4 ${PUBLIC_IP} 不同; 按唯一默认出口网卡确认"
    else
        die "无法确认网卡 ${IFACE} 与公网 IPv4 ${PUBLIC_IP} 的对应关系 (默认出口 ${DEFAULT_DEV:-未知}, IPv4 网卡 ${V4_IFACES:-无}), 停止部署以免写入错误 NAT 规则"
    fi
fi


# ============================================================
# 5. 安装官方 sing-box
# ============================================================

log "安装 sing-box 官方稳定版"

install -d -m 0755 /etc/apt/keyrings

if [[ ! -s /etc/apt/keyrings/sagernet.asc ]]; then
    KEY_TMP="$(mktemp /etc/apt/keyrings/sagernet.asc.XXXXXX)"
    if ! curl -fsSL --connect-timeout 10 --max-time 30 --retry 3 \
        https://sing-box.app/gpg.key \
        -o "${KEY_TMP}"; then
        rm -f "${KEY_TMP}"
        die "下载 sing-box 软件源签名密钥失败"
    fi
    mv -f "${KEY_TMP}" /etc/apt/keyrings/sagernet.asc
fi

chmod 0644 /etc/apt/keyrings/sagernet.asc

if [[ ! -f /etc/apt/sources.list.d/sagernet.sources ]]; then
    cat > /etc/apt/sources.list.d/sagernet.sources <<'EOF'
Types: deb
URIs: https://deb.sagernet.org/
Suites: *
Components: *
Enabled: yes
Signed-By: /etc/apt/keyrings/sagernet.asc
EOF
fi

apt-get update
apt-get install -y sing-box

command -v sing-box >/dev/null ||
    die "sing-box 安装失败"

sing-box version | head -n 1 || true

# 官方单元自带的安全项（NoNewPrivileges / ProtectSystem / PrivateTmp 等）保持原样，
# 这里只做两件事：改成官方 sing-box 用户，以及补上 443 绑定所需的能力
if ! id -u sing-box >/dev/null 2>&1; then
    warn "未找到 sing-box 用户, 按系统用户约定补建 (no-login, 无家目录)"
    useradd --system --no-create-home --shell /usr/sbin/nologin sing-box ||
        die "创建 sing-box 用户失败"
fi

install -d -m 0750 -o sing-box -g sing-box /var/lib/sing-box

install -d -m 0755 \
    /etc/systemd/system/sing-box.service.d

cat > /etc/systemd/system/sing-box.service.d/override.conf <<'EOF'
[Service]
# 不用 root 运行：改用官方 sing-box 用户，静态用户因此关闭 DynamicUser
User=sing-box
Group=sing-box
DynamicUser=no
EOF

systemctl daemon-reload


# ============================================================
# 6. 生成认证信息
# ============================================================

log "生成随机密钥"

UUID="$(cat /proc/sys/kernel/random/uuid)"

HY2_PASSWORD="$(openssl rand -hex 24)"
OBFS_PASSWORD="$(openssl rand -hex 24)"

SHORT_ID="$(openssl rand -hex 8)"

REALITY_KEYS="$(sing-box generate reality-keypair)"

PRIVATE_KEY="$(
    awk '/PrivateKey:/ {print $2}' <<< "${REALITY_KEYS}"
)"

PUBLIC_KEY="$(
    awk '/PublicKey:/ {print $2}' <<< "${REALITY_KEYS}"
)"

[[ -n "${PRIVATE_KEY}" && -n "${PUBLIC_KEY}" ]] ||
    die "Reality 密钥生成失败"

install -d -m 0700 "${CONFIG_DIR}" "${CERT_DIR}"

# ============================================================
# 7. 生成 Hysteria2 自签名证书
# ============================================================

log "生成 Hysteria2 TLS 证书"

openssl req -x509 -newkey ec \
    -pkeyopt ec_paramgen_curve:P-256 \
    -nodes \
    -keyout "${CERT_DIR}/server.key" \
    -out "${CERT_DIR}/server.crt" \
    -days 3650 \
    -subj "/CN=${HY2_SNI}" \
    -addext "subjectAltName=DNS:${HY2_SNI}"

chmod 0600 "${CERT_DIR}/server.key"
chmod 0644 "${CERT_DIR}/server.crt"

# ============================================================
# 8. 生成 sing-box 配置
# ============================================================

log "生成 sing-box 服务端配置"

cat > "${CONFIG_DIR}/config.json" <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "0.0.0.0",
      "listen_port": ${VLESS_PORT},
      "users": [
        {
          "uuid": "${UUID}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "${VLESS_SNI}",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "${VLESS_SNI}",
            "server_port": 443
          },
          "private_key": "${PRIVATE_KEY}",
          "short_id": ["${SHORT_ID}"]
        }
      }
    },
    {
      "type": "hysteria2",
      "tag": "hysteria2",
      "listen": "0.0.0.0",
      "listen_port": ${HY2_PORT},
      "up_mbps": ${HY2_UP_MBPS},
      "down_mbps": ${HY2_DOWN_MBPS},
      "users": [
        {
          "password": "${HY2_PASSWORD}"
        }
      ],
      "obfs": {
        "type": "salamander",
        "password": "${OBFS_PASSWORD}"
      },
      "tls": {
        "enabled": true,
        "server_name": "${HY2_SNI}",
        "alpn": ["h3"],
        "certificate_path": "${CERT_DIR}/server.crt",
        "key_path": "${CERT_DIR}/server.key"
      }
    }
  ]
}
EOF

chmod 0600 "${CONFIG_DIR}/config.json"

log "检查 sing-box 配置"

sing-box check -c "${CONFIG_DIR}/config.json"

# ============================================================
# 9. 配置 1GB Swap
# ============================================================

log "检查并配置 ${SWAP_SIZE} Swap"

SWAP_TOTAL_KB="$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)"

if (( SWAP_TOTAL_KB > 0 )); then
    if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
        echo "/swapfile 已启用, 沿用现有 Swap"
        grep -Fqx '/swapfile none swap sw 0 0' /etc/fstab ||
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
    else
        warn "已存在其他 Swap (${SWAP_TOTAL_KB} kB), 按约定不擅自新增, 跳过创建"
    fi
elif [[ -e /swapfile ]]; then
    # 重复执行时常见：/swapfile 还在但当前未启用（例如被手工 swapoff，或 fstab 条目缺失）
    if blkid -p -s TYPE -o value /swapfile 2>/dev/null | grep -qx 'swap' &&
        swapon /swapfile 2>/dev/null &&
        swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
        echo "/swapfile 已存在, 重新启用"
        grep -Fqx '/swapfile none swap sw 0 0' /etc/fstab ||
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
    else
        die "/swapfile 已存在但不是可用的 swap 文件, 请人工确认后删除或重新启用"
    fi
else
    create_swap() {
        fallocate -l "${SWAP_SIZE}" /swapfile 2>/dev/null ||
            dd if=/dev/zero of=/swapfile bs=1M count=1024 status=progress
        chmod 0600 /swapfile
        mkswap /swapfile >/dev/null
        swapon /swapfile
    }

    if ! create_swap; then
        swapoff /swapfile 2>/dev/null || true
        rm -f /swapfile
        die "Swap 创建或启用失败, 已清理 /swapfile"
    fi

    if ! swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
        swapoff /swapfile 2>/dev/null || true
        rm -f /swapfile
        die "Swap 启用后校验失败, 已清理 /swapfile"
    fi

    grep -Fqx '/swapfile none swap sw 0 0' /etc/fstab ||
        echo '/swapfile none swap sw 0 0' >> /etc/fstab

    echo "已启用 /swapfile (${SWAP_SIZE})"
fi


# ============================================================
# 10. BBR + FQ + TCP/UDP 缓冲区优化
# ============================================================

log "配置内核参数"

# Debian 13 上 BBR / FQ 多为模块，先加载再写 sysctl
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true

cat > /etc/sysctl.d/99-sing-box.conf <<'EOF'
# 内存管理
vm.swappiness=10

# BBR + FQ
net.core.default_qdisc=fq

# TCP / UDP 缓冲区上限（16 MiB）
net.core.rmem_max=16777216
net.core.wmem_max=16777216

# TCP 自动缓冲区范围
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216

# TCP 优化
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_mtu_probing=1
EOF

# 检查内核是否支持 BBR
AVAILABLE_CC="$(
    sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true
)"

if grep -qw bbr <<< "${AVAILABLE_CC}"; then
    echo 'net.ipv4.tcp_congestion_control=bbr' \
        >> /etc/sysctl.d/99-sing-box.conf
else
    warn "当前内核不支持 BBR, 跳过 BBR 设置"
fi

# 应用内核参数
sysctl -p /etc/sysctl.d/99-sing-box.conf >/dev/null

CURRENT_CC="$(sysctl -n net.ipv4.tcp_congestion_control)"
CURRENT_QDISC="$(sysctl -n net.core.default_qdisc)"

# default_qdisc 只是默认值，实际网卡队列才算数
IFACE_QDISC="$(
    tc qdisc show dev "${IFACE}" 2>/dev/null |
    awk 'NR==1 {print $2}' || true
)"

if [[ "${CURRENT_CC}" == "bbr" ]]; then
    log "BBR 已成功启用"
else
    warn "BBR 未启用: CC=${CURRENT_CC}"
fi

if [[ "${CURRENT_QDISC}" == "fq" && "${IFACE_QDISC}" == "fq" ]]; then
    log "FQ 已成功启用: 网卡 ${IFACE} 队列为 fq"
else
    warn "FQ 未完全生效: default_qdisc=${CURRENT_QDISC}, 网卡队列=${IFACE_QDISC:-未知}"
fi


# ============================================================
# 11. Hysteria2 UDP 端口跳跃 NAT
# ============================================================

log "配置 UDP ${HOP_START}-${HOP_END} NAT 转发"

cat > "${CONFIG_DIR}/hy2-hop.nft" <<EOF
table inet singbox_hy2hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname "${IFACE}" udp dport ${HOP_START}-${HOP_END} redirect to :${HY2_PORT}
  }
}
EOF

# 只做语法检查，不动任何现有规则
nft -c -f "${CONFIG_DIR}/hy2-hop.nft"

if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    warn "已存在 singbox_hy2hop 表, 启动时会先清理再按当前规则重建"
fi

cat > /usr/local/sbin/sing-box-hop-up <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

# 首次安装、规则更新、异常残留都走同一条路径：
# 先删旧表再按当前规则文件重建，避免多条 prerouting 规则叠加
if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    nft delete table inet singbox_hy2hop
fi

nft -f "${CONFIG_DIR}/hy2-hop.nft"
EOF

cat > /usr/local/sbin/sing-box-hop-down <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# 服务停止时把表删掉，避免旧规则继续劫持 UDP 端口段
nft delete table inet singbox_hy2hop 2>/dev/null || true
EOF

chmod 0755 \
    /usr/local/sbin/sing-box-hop-up \
    /usr/local/sbin/sing-box-hop-down

# 独立 systemd 服务，负责开机恢复与停止清理 NAT 规则
cat > /etc/systemd/system/sing-box-hop.service <<'EOF'
[Unit]
Description=sing-box Hysteria2 UDP Port Hopping NAT
Wants=network-online.target
After=network-online.target nftables.service sing-box.service
Requires=sing-box.service
PartOf=sing-box.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/sing-box-hop-up
ExecReload=/usr/local/sbin/sing-box-hop-up
ExecStop=/usr/local/sbin/sing-box-hop-down

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload


# ============================================================
# 12. 生成 Mihomo 单行节点
# ============================================================

log "生成 Mihomo YAML"

CERT_FP="$(
    openssl x509 -noout -fingerprint -sha256 \
    -inform pem -in "${CERT_DIR}/server.crt" |
    cut -d= -f2
)"

install -m 0600 /dev/null "${CLIENT_FILE}"

cat > "${CLIENT_FILE}" <<EOF
proxies:
  - {name: '🇸🇬 vless', type: vless, server: ${PUBLIC_IP}, port: ${VLESS_PORT}, uuid: ${UUID}, network: tcp, udp: true, tls: true, flow: xtls-rprx-vision, servername: ${VLESS_SNI}, client-fingerprint: chrome, reality-opts: {public-key: ${PUBLIC_KEY}, short-id: ${SHORT_ID}}}
  - {name: '🇸🇬 hysteria2', type: hysteria2, server: ${PUBLIC_IP}, port: ${HY2_PORT}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
  - {name: '🇸🇬 hysteria2-hop', type: hysteria2, server: ${PUBLIC_IP}, port: ${HY2_PORT}, ports: ${HOP_START}-${HOP_END}, hop-interval: ${HOP_INTERVAL}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
EOF

chmod 0600 "${CLIENT_FILE}"

# ============================================================
# 13. 启动前校验
# ============================================================

log "启动前校验"

CONFIG_FILE="${CONFIG_DIR}/config.json"

# 降权运行后，配置与私钥必须归 sing-box 所有，否则服务读不到
chown -R sing-box:sing-box "${CONFIG_DIR}"
chmod 0750 "${CONFIG_DIR}" "${CERT_DIR}"
chmod 0600 "${CONFIG_FILE}" "${CERT_DIR}/server.key"
chmod 0644 "${CERT_DIR}/server.crt"

[[ -f "${CONFIG_FILE}" ]] || die "配置文件不存在: ${CONFIG_FILE}"
[[ "$(stat -c '%a' "${CONFIG_FILE}")" == "600" ]] ||
    die "配置文件权限不是 600, 当前为 $(stat -c '%a' "${CONFIG_FILE}")"
[[ "$(stat -c '%U' "${CONFIG_FILE}")" == "sing-box" ]] ||
    die "配置文件属主不是 sing-box, 当前为 $(stat -c '%U' "${CONFIG_FILE}")"

[[ -f "${CERT_DIR}/server.crt" && -f "${CERT_DIR}/server.key" ]] ||
    die "证书或私钥文件缺失"

if ! diff <(openssl x509 -in "${CERT_DIR}/server.crt" -pubkey -noout 2>/dev/null) \
          <(openssl pkey -in "${CERT_DIR}/server.key" -pubout 2>/dev/null) >/dev/null; then
    die "Hysteria2 证书与私钥不匹配"
fi

# Reality 密钥完整性：配置里的私钥、公钥、short_id 必须与生成值一致
CFG_PRIV="$(
    sed -n 's/.*"private_key"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${CONFIG_FILE}" |
    head -1 || true
)"
CFG_SID="$(
    sed -n 's/.*"short_id"[[:space:]]*:[[:space:]]*\["\([^"]*\)"\].*/\1/p' "${CONFIG_FILE}" |
    head -1 || true
)"

[[ -n "${CFG_PRIV}" && -n "${CFG_SID}" ]] ||
    die "配置中的 Reality 私钥或 short_id 缺失"
[[ "${CFG_PRIV}" == "${PRIVATE_KEY}" ]] ||
    die "配置中的 Reality 私钥与生成值不一致"
[[ "${CFG_SID}" == "${SHORT_ID}" ]] ||
    die "配置中的 Reality short_id 与生成值不一致"
[[ -n "${PUBLIC_KEY}" ]] || die "Reality 公钥为空"

sing-box check -c "${CONFIG_FILE}" ||
    die "sing-box 配置校验失败"

# journald 限总量，保证失败时 journalctl 仍有内容可看
install -d -m 0755 /etc/systemd/journald.conf.d

cat > /etc/systemd/journald.conf.d/99-sing-box.conf <<'EOF'
[Journal]
SystemMaxUse=200M
SystemMaxFileSize=50M
EOF

systemctl restart systemd-journald 2>/dev/null ||
    warn "journald 重启失败, 日志容量上限将在下次重启后生效"

# 生效用户与能力校验（drop-in 不再声明能力，生效值来自官方单元默认集）
systemctl daemon-reload >/dev/null

EFFECTIVE_USER="$(systemctl show -p User --value sing-box 2>/dev/null || true)"

[[ "${EFFECTIVE_USER}" == "sing-box" ]] ||
    die "systemd 生效用户不是 sing-box (当前: ${EFFECTIVE_USER:-空})"

EFFECTIVE_EXEC="$(systemctl show -p ExecStart --value sing-box 2>/dev/null || true)"

if ! grep -qE 'config\.json|-C /etc/sing-box' <<< "${EFFECTIVE_EXEC}"; then
    die "sing-box 单元的启动参数未指向 ${CONFIG_FILE}"
fi

EFFECTIVE_CAPS="$(
    systemctl show -p CapabilityBoundingSet --value sing-box 2>/dev/null || true
)"

CAP_DEFAULTS="cap_net_admin cap_net_raw cap_net_bind_service cap_sys_ptrace cap_dac_read_search"

if grep -qi 'cap_' <<< "${EFFECTIVE_CAPS}"; then
    CAP_MISSING=""

    for cap in ${CAP_DEFAULTS}; do
        grep -qi "${cap}" <<< "${EFFECTIVE_CAPS}" || CAP_MISSING="${CAP_MISSING} ${cap}"
    done

    grep -qi 'cap_net_bind_service' <<< "${EFFECTIVE_CAPS}" ||
        die "生效能力集缺少 CAP_NET_BIND_SERVICE, 无法绑定 ${VLESS_PORT}/${HY2_PORT} (当前: ${EFFECTIVE_CAPS})"

    if [[ -n "${CAP_MISSING}" ]]; then
        warn "生效能力集与官方单元默认值不一致, 缺少: ${CAP_MISSING# } (当前: ${EFFECTIVE_CAPS})"
    else
        echo "生效能力集与官方单元默认值一致"
    fi
else
    warn "systemd 返回的能力集为位掩码或空值 (${EFFECTIVE_CAPS:-空}), 改由启动后的 ${VLESS_PORT}/${HY2_PORT} 监听结果确认"
fi


# ============================================================
# 14. 启动服务
# ============================================================

log "启动 sing-box"

systemctl enable sing-box
systemctl restart sing-box

if ! systemctl is-active --quiet sing-box; then
    journalctl -u sing-box -n 80 --no-pager
    die "sing-box 启动失败"
fi

sleep 2

# 降权后 IPv4/IPv6 的 443 绑定全靠 CAP_NET_BIND_SERVICE，绑不上就明确报出来
if ! ss -lntH "sport = :${VLESS_PORT}" | grep -q .; then
    journalctl -u sing-box -n 80 --no-pager
    die "sing-box 未监听 TCP ${VLESS_PORT}: 请依次查看 systemctl status sing-box, journalctl -u sing-box, ss -lntup, 确认端口与启动报错"
fi

if ! ss -lnuH "sport = :${HY2_PORT}" | grep -q .; then
    journalctl -u sing-box -n 80 --no-pager
    die "sing-box 未监听 UDP ${HY2_PORT} (Hysteria2): 请依次查看 systemctl status sing-box, journalctl -u sing-box, ss -lntup, 确认端口与启动报错"
fi

log "启用 UDP 端口跳跃"

systemctl enable sing-box-hop
systemctl restart sing-box-hop

if ! systemctl is-active --quiet sing-box-hop; then
    journalctl -u sing-box-hop -n 80 --no-pager
    die "端口跳跃 NAT 服务启动失败"
fi

nft list table inet singbox_hy2hop >/dev/null 2>&1 ||
    die "端口跳跃 NAT 表未生效"

# ============================================================
# 15. 最终检查
# ============================================================

log "最终检查"

echo "---- 监听端口 ----"
ss -lntup | grep -E ":(${VLESS_PORT}|${HY2_PORT})([[:space:]]|$)" || true

echo
echo "---- NAT 规则 ----"
nft list table inet singbox_hy2hop

echo
echo "---- BBR / FQ ----"
sysctl net.ipv4.tcp_congestion_control
sysctl net.core.default_qdisc
echo "网卡队列: $(tc qdisc show dev "${IFACE}" 2>/dev/null | awk 'NR==1 {print $0}')"

echo
echo "---- UDP 缓冲区 ----"
sysctl net.core.rmem_max
sysctl net.core.wmem_max

echo
echo "---- Swap ----"
swapon --show

echo
echo "---- 服务状态 ----"
systemctl --no-pager --full status sing-box | head -n 12 || true
systemctl --no-pager --full status sing-box-hop | head -n 8 || true

echo
echo "---- 最近日志 ----"
journalctl -u sing-box -n 20 --no-pager || true

echo
echo "---- 防火墙放行清单 (脚本不改动任何现有规则) ----"
echo "TCP ${VLESS_PORT}"
echo "UDP ${HY2_PORT}"
echo "UDP ${HOP_START}-${HOP_END}"

if nft list table inet filter >/dev/null 2>&1; then
    INPUT_POLICY="$(
        nft list chain inet filter input 2>/dev/null |
            sed -n 's/.*policy \([a-z]*\).*/\1/p' |
            head -n 1 || true
    )"

    if [[ "${INPUT_POLICY}" == "drop" ]]; then
        warn "检测到 inet filter input 默认 drop, 请手工放行 TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
    fi
else
    echo "未启用 nft inet filter 防火墙, 端口默认放行"
fi

echo
echo "---- Mihomo 配置 ----"
echo "${CLIENT_FILE}"

echo
echo "=========================================="
echo "部署完成: 服务端就绪"
echo "客户端配置: cat ${CLIENT_FILE}"
echo "Hysteria2 服务端带宽: ${HY2_UP_MBPS}/${HY2_DOWN_MBPS} Mbps"
echo "Mihomo HY2 默认带宽: ${CLIENT_UP_MBPS}/${CLIENT_DOWN_MBPS} Mbps"
echo "Hysteria2 Hop: UDP ${HOP_START}-${HOP_END}, 间隔 ${HOP_INTERVAL} 秒"
echo "=========================================="
echo "注意: 服务端就绪不代表客户端连接已经验证."

# ============================================================
# 16. 部署后巡检
# ============================================================

# 巡检阶段不因单项失败而中断，逐项统计后统一给出结论与退出码
trap - ERR
set +e
set -u

CONFIG="/etc/sing-box/config.json"
PASS=0
WARN=0
FAIL=0

ok()   { echo -e "\033[32m[通过]\033[0m $*"; PASS=$((PASS+1)); }
warn() { echo -e "\033[33m[警告]\033[0m $*"; WARN=$((WARN+1)); }
fail() { echo -e "\033[31m[失败]\033[0m $*"; FAIL=$((FAIL+1)); }

echo "========== sing-box 部署后巡检 =========="
echo "时间: $(date '+%F %T %Z')"
echo

# 依赖命令先行检查：巡检脚本不安装软件包，缺依赖先提示再退出，避免后续出现 command not found
MISSING_CMDS=""

for cmd in ss nft openssl sing-box; do
    command -v "${cmd}" >/dev/null 2>&1 || MISSING_CMDS="${MISSING_CMDS} ${cmd}"
done

if [[ -n "${MISSING_CMDS}" ]]; then
    fail "缺少依赖命令: ${MISSING_CMDS# }, 请先执行 apt-get update && apt-get install -y nftables iproute2 openssl 并确认 sing-box 已安装"
    exit 1
fi
echo

# 0. 系统版本与软件源
echo "========== 0. 系统版本与软件源 =========="

if [[ -r /etc/os-release ]]; then
    . /etc/os-release

    if [[ "${ID}" == "debian" ]] &&
        [[ "${VERSION_ID}" == "13" || "${VERSION_CODENAME:-}" == "trixie" ]]; then
        ok "系统为 Debian 13 (${VERSION_CODENAME:-trixie})"
    else
        fail "系统不是 Debian 13: ${PRETTY_NAME:-${ID} ${VERSION_ID}}"
    fi
else
    fail "无法读取 /etc/os-release"
fi

SOURCES_FILES=()

if [[ -f /etc/apt/sources.list ]]; then
    SOURCES_FILES+=("/etc/apt/sources.list")
fi

while IFS= read -r file; do
    SOURCES_FILES+=("${file}")
done < <(
    find /etc/apt/sources.list.d -maxdepth 1 -type f \
        \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | sort
)

if (( ${#SOURCES_FILES[@]} > 0 )); then
    SOURCES_TEXT="$(cat "${SOURCES_FILES[@]}" 2>/dev/null)"

    if grep -qiE 'ubuntu\.com|jammy|noble' <<< "${SOURCES_TEXT}"; then
        fail "apt 源混有 Ubuntu 条目"
    elif grep -qiE 'bookworm' <<< "${SOURCES_TEXT}"; then
        fail "apt 源仍指向 bookworm"
    elif grep -qiE 'trixie' <<< "${SOURCES_TEXT}"; then
        ok "apt 源包含 trixie (已检查 ${#SOURCES_FILES[@]} 个文件)"
    else
        fail "apt 源未指向 trixie"
    fi
else
    fail "未找到任何 apt 源配置文件"
fi

echo

# 1. 配置文件
echo "========== 1. sing-box 配置 =========="

if [[ -f "${CONFIG}" ]]; then
    ok "配置文件存在"

    if sing-box check -c "${CONFIG}" >/dev/null 2>&1; then
        ok "sing-box 配置校验通过"
    else
        fail "sing-box 配置校验失败"
        sing-box check -c "${CONFIG}"
    fi

    if grep -q '"ignore_client_bandwidth"' "${CONFIG}"; then
        fail "仍然存在 ignore_client_bandwidth"
    else
        ok "未配置 ignore_client_bandwidth"
    fi

    grep -q "\"up_mbps\": ${HY2_UP_MBPS}" "${CONFIG}" \
        && ok "服务端上传带宽 ${HY2_UP_MBPS} Mbps" \
        || fail "服务端上传带宽不是预期的 ${HY2_UP_MBPS} Mbps"

    grep -q "\"down_mbps\": ${HY2_DOWN_MBPS}" "${CONFIG}" \
        && ok "服务端下载带宽 ${HY2_DOWN_MBPS} Mbps" \
        || fail "服务端下载带宽不是预期的 ${HY2_DOWN_MBPS} Mbps"

    if grep -q "\"listen_port\": ${VLESS_PORT}" "${CONFIG}" &&
        grep -q "\"listen_port\": ${HY2_PORT}" "${CONFIG}"; then
        ok "配置包含 ${VLESS_PORT}/${HY2_PORT} 监听端口"
    else
        fail "未找到预期的 ${VLESS_PORT}/${HY2_PORT} 监听端口"
    fi

    grep -q '"type": "vless"' "${CONFIG}" \
        && ok "VLESS 入站存在" \
        || fail "未找到 VLESS 入站"

    grep -q '"type": "hysteria2"' "${CONFIG}" \
        && ok "Hysteria2 入站存在" \
        || fail "未找到 Hysteria2 入站"
else
    fail "配置文件不存在"
fi
echo

# 2. systemd 服务
echo "========== 2. 服务状态 =========="

for svc in sing-box sing-box-hop; do
    if systemctl is-active --quiet "${svc}"; then
        ok "${svc} 正在运行"
    else
        fail "${svc} 未运行"
        systemctl --no-pager --full status "${svc}" | tail -10
    fi

    if systemctl is-enabled --quiet "${svc}"; then
        ok "${svc} 已设置开机启动"
    else
        fail "${svc} 未设置开机启动"
    fi
done
echo

# 3. 端口监听
echo "========== 3. 端口监听 =========="

ss -lntH "sport = :${VLESS_PORT}" | grep -q . \
    && ok "TCP ${VLESS_PORT} 正在监听" \
    || fail "TCP ${VLESS_PORT} 未监听"

ss -lnuH "sport = :${HY2_PORT}" | grep -q . \
    && ok "UDP ${HY2_PORT} 正在监听" \
    || fail "UDP ${HY2_PORT} 未监听"

echo "-- TCP ${VLESS_PORT} --"
ss -lntp "sport = :${VLESS_PORT}"
echo "-- UDP ${HY2_PORT} --"
ss -lnup "sport = :${HY2_PORT}"
echo

# 4. Hysteria2 端口跳跃
echo "========== 4. Hysteria2 Hop =========="

if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    ok "nftables 跳跃表存在"

    if nft list table inet singbox_hy2hop |
        grep -Eq "udp dport ${HOP_START}-${HOP_END} redirect to :${HY2_PORT}"; then
        ok "UDP ${HOP_START}-${HOP_END} 转发到 UDP ${HY2_PORT}"
    else
        fail "端口跳跃规则不符合预期"
    fi

    nft list table inet singbox_hy2hop
else
    fail "nftables 跳跃表不存在"
fi
echo

# 5. 网络参数
echo "========== 5. 网络优化 =========="

CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)
SWAPPINESS=$(sysctl -n vm.swappiness 2>/dev/null || echo unknown)
RBUF=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
WBUF=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)

[[ "${CC}" == "bbr" ]] \
    && ok "TCP 拥塞控制为 BBR" \
    || fail "TCP 拥塞控制异常: ${CC}"

[[ "${QDISC}" == "fq" ]] \
    && ok "默认队列算法为 FQ" \
    || fail "默认队列算法异常: ${QDISC}"

[[ "${SWAPPINESS}" == "10" ]] \
    && ok "swappiness 为 10" \
    || warn "swappiness 当前为 ${SWAPPINESS}"

(( RBUF >= 16777216 )) \
    && ok "接收缓冲区符合预期" \
    || warn "rmem_max=${RBUF}"

(( WBUF >= 16777216 )) \
    && ok "发送缓冲区符合预期" \
    || warn "wmem_max=${WBUF}"

echo

# 6. Swap
echo "========== 6. Swap =========="

SWAP_TOTAL=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo)

if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/swapfile'; then
    if (( SWAP_TOTAL >= 900000 )); then
        ok "Swap 容量约 1GB"
    else
        fail "Swap 容量不足 1GB"
    fi
    ok "/swapfile 已启用"
elif (( SWAP_TOTAL > 0 )); then
    # 机器上已有其他 Swap 时部署按约定不新增 /swapfile，这里记为警告而非失败
    warn "未使用 /swapfile, 当前由其他 Swap 提供 ${SWAP_TOTAL} kB"
else
    fail "Swap 容量不足 1GB"
    fail "/swapfile 未启用"
fi

free -h
swapon --show
echo

# 7. 证书
echo "========== 7. Hysteria2 证书 =========="

CERT=$(sed -n 's/.*"certificate_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${CONFIG}" | head -1)
KEY=$(sed -n 's/.*"key_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${CONFIG}" | head -1)

if [[ -n "${CERT}" && -f "${CERT}" ]]; then
    ok "证书文件存在: ${CERT}"

    if openssl x509 -in "${CERT}" -noout -checkend 2592000 >/dev/null 2>&1; then
        ok "证书至少还有 30 天有效期"
    else
        fail "证书无效或将在 30 天内过期"
    fi

    openssl x509 -in "${CERT}" -noout -subject -dates -fingerprint -sha256
else
    fail "证书文件不存在或路径读取失败"
fi

if [[ -n "${KEY}" && -f "${KEY}" ]]; then
    ok "证书私钥文件存在"

    if diff <(openssl x509 -in "${CERT}" -pubkey -noout 2>/dev/null) \
             <(openssl pkey -in "${KEY}" -pubout 2>/dev/null) >/dev/null; then
        ok "证书与私钥匹配"
    else
        fail "证书与私钥不匹配"
    fi

    PERM=$(stat -c '%a' "${KEY}")
    [[ "${PERM}" == "600" ]] \
        && ok "私钥权限为 600" \
        || warn "私钥权限为 ${PERM}, 建议检查"
else
    fail "证书私钥不存在"
fi
echo

# 8. 防火墙
echo "========== 8. 防火墙 =========="

# Debian 默认不装 ufw，改查 nftables
if ! command -v nft >/dev/null 2>&1; then
    fail "未安装 nftables"
elif nft list table inet filter >/dev/null 2>&1; then
    INPUT_POLICY="$(
        nft list chain inet filter input 2>/dev/null |
            sed -n 's/.*policy \([a-z]*\).*/\1/p' |
            head -n 1
    )"

    if [[ "${INPUT_POLICY}" == "drop" ]]; then
        warn "nftables inet filter input 策略为 drop, 请确认 UDP ${HY2_PORT} 与 UDP ${HOP_START}-${HOP_END} 已放行"
    else
        ok "nftables 未启用默认拒绝策略 (input policy: ${INPUT_POLICY:-未知})"
    fi
else
    ok "未启用 nft inet filter 防火墙 (端口默认放行)"
fi

# nftables.service 未启用时开机不会加载 /etc/nftables.conf，flush ruleset 也不会执行
if systemctl is-enabled --quiet nftables 2>/dev/null; then
    if [[ -f /etc/nftables.conf ]] &&
        grep -qE '^[[:space:]]*flush ruleset' /etc/nftables.conf; then
        warn "nftables.service 已启用且 /etc/nftables.conf 含 flush ruleset: 重启会清掉端口跳跃表, 需把跳跃规则并入 /etc/nftables.conf, 或重启后重载 sing-box-hop"
    fi
else
    ok "nftables 未启用, 开机不加载 /etc/nftables.conf, 端口跳跃表由 sing-box-hop 重建, 重启不会丢失"
fi
echo

# 9. 开机启动与最近启动时间
echo "========== 9. 系统启动信息 =========="

echo "本次启动时间: $(uptime -s)"
echo "运行时间: $(uptime -p)"

echo
echo "========== 巡检汇总 =========="
echo "通过: ${PASS}"
echo "警告: ${WARN}"
echo "失败: ${FAIL}"

if (( FAIL == 0 && WARN == 0 )); then
    echo -e "\033[32m最终结果: 全部检查通过, 可以断开 SSH.\033[0m"
    exit 0
elif (( FAIL == 0 )); then
    echo -e "\033[33m最终结果: 无失败项, 但存在警告, 请确认后再结束.\033[0m"
    exit 0
else
    echo -e "\033[31m最终结果: 存在失败项, 请先排查.\033[0m"
    exit 1
fi
