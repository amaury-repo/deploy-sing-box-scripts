#!/usr/bin/env bash
set -Eeuo pipefail

# 风格约定: 中文文案照常写, 标点统一用英文半角; bash 变量引用一律写成 ${VAR}

# ============================================================
# sing-box: VLESS Reality + Hysteria2 Port Hopping
# 部署 + 部署后巡检 (一次运行完成), Debian 13 (trixie)
# 自动分支: 读取默认出口网卡, 有公网 IPv6 就按双栈 (IPv4 + IPv6) 部署, 没有就按纯 IPv4 部署
# 主机层防火墙: nftables 入站默认拒绝, 仅放行 SSH 端口 + 443 + 端口跳跃段
# ============================================================

# ---------- 固定参数 ----------
VLESS_PORT=443
HY2_PORT=443

# Hysteria2 服务端带宽 (Mbps): 无法自动探测, 部署时会询问服务器实际带宽 (直接回车沿用 300),
# 服务端 up/down 自动取该值的 80% (向下取整, 给 Brutal 留余量), 例如实际 300 写 240/240, 1Gbps 写 800/800;
# 非交互环境 (或不想被询问) 用环境变量 HY2_BANDWIDTH 在部署命令前指定, 设了就不再询问:
#   HY2_BANDWIDTH=300 bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13.sh)
HY2_DEFAULT_BANDWIDTH=300
HY2_BANDWIDTH="${HY2_BANDWIDTH:-}"
HY2_UP_MBPS=""
HY2_DOWN_MBPS=""

# Mihomo 客户端带宽限制 (Mbps)
CLIENT_UP_MBPS=40
CLIENT_DOWN_MBPS=80

# apt-get 与拉取 gpg key 强制走 IPv4: 双栈主机 apt 源走 IPv6 偶有超时, 强制 IPv4 更稳;
# 纯 IPv4 主机上无副作用; 需要改回时设置环境变量 APT_FORCE_IPV4=false
APT_FORCE_IPV4="${APT_FORCE_IPV4:-true}"

VLESS_SNI="www.apple.com"
HY2_SNI="addons.mozilla.org"

HOP_START=50000
HOP_END=51000
HOP_INTERVAL=30

# SSH 端口: 部署开始时自动探测 sshd 当前端口作为默认值, 可直接回车沿用;
# 也可通过环境变量 SSHD_PORT 显式指定 (非交互环境未指定时用探测结果)
SSHD_PORT="${SSHD_PORT:-}"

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

# 校验 SSH 端口: 1-65535, 且不能与 443 (VLESS/Hysteria2) 或端口跳跃段冲突
validate_ssh_port() {
    local p="${1}"

    [[ "${p}" =~ ^[0-9]{1,5}$ ]] || return 1
    p="$((10#${p}))"
    (( p >= 1 && p <= 65535 )) || return 1
    (( p != VLESS_PORT && p != HY2_PORT )) || return 1
    (( p < HOP_START || p > HOP_END )) || return 1
    return 0
}

# 探测 sshd 当前端口: 依次看实际监听 (ss), 生效配置 (sshd -T), 配置文件 (Port 行)
# 结果写入 SSHD_DETECT_PORTS (空格分隔, 升序); 探测不到时为空
detect_sshd_ports() {
    local ports=""
    local cfg_files=()
    local cfg

    SSHD_DETECT_PORTS=""
    SSHD_DETECT_SOURCE=""

    if command -v ss >/dev/null 2>&1; then
        ports="$(
            ss -lntp 2>/dev/null |
                awk '/"sshd"/ {print $4}' |
                sed 's/.*://' |
                grep -E '^[0-9]+$' |
                sort -nu |
                tr '\n' ' ' || true
        )"
        ports="${ports% }"
        if [[ -n "${ports}" ]]; then
            SSHD_DETECT_SOURCE="ss 实际监听"
        fi
    fi

    if [[ -z "${ports}" ]] && command -v sshd >/dev/null 2>&1; then
        ports="$(
            sshd -T 2>/dev/null |
                awk '$1 == "port" {print $2}' |
                grep -E '^[0-9]+$' |
                sort -nu |
                tr '\n' ' ' || true
        )"
        ports="${ports% }"
        if [[ -n "${ports}" ]]; then
            SSHD_DETECT_SOURCE="sshd -T 生效配置"
        fi
    fi

    if [[ -z "${ports}" ]]; then
        [[ -f /etc/ssh/sshd_config ]] && cfg_files+=(/etc/ssh/sshd_config)
        for cfg in /etc/ssh/sshd_config.d/*.conf; do
            [[ -f "${cfg}" ]] && cfg_files+=("${cfg}")
        done
        if (( ${#cfg_files[@]} > 0 )); then
            ports="$(
                grep -hiE '^[[:space:]]*Port[[:space:]]+[0-9]+' "${cfg_files[@]}" 2>/dev/null |
                    awk '{print $2}' |
                    sort -nu |
                    tr '\n' ' ' || true
            )"
            ports="${ports% }"
            if [[ -n "${ports}" ]]; then
                SSHD_DETECT_SOURCE="sshd 配置文件"
            fi
        fi
    fi

    SSHD_DETECT_PORTS="${ports}"
}

# 部署开始时确认 SSH 端口: 先自动探测 sshd 当前端口作默认值, 交互时回车沿用, 也可输入其它端口;
# 探测不到时无默认值, 必须手动输入; 非交互环境优先用 SSHD_PORT, 其次用探测结果, 都没有则报错退出
prompt_ssh_port() {
    local input=""
    local hint=""

    detect_sshd_ports

    if [[ -n "${SSHD_DETECT_PORTS}" ]]; then
        hint="${SSHD_DETECT_PORTS%% *}"
        if ! validate_ssh_port "${hint}"; then
            warn "探测到 sshd 端口 ${hint} (来源: ${SSHD_DETECT_SOURCE}), 但不可用 (与 ${VLESS_PORT} 或 ${HOP_START}-${HOP_END} 冲突或超范围), 忽略"
            hint=""
        elif [[ "${SSHD_DETECT_PORTS}" == *" "* ]]; then
            echo "检测到 sshd 当前监听端口: ${SSHD_DETECT_PORTS} (来源: ${SSHD_DETECT_SOURCE}; 有多个, 默认沿用第一个 ${hint})"
        else
            echo "检测到 sshd 当前监听端口: ${hint} (来源: ${SSHD_DETECT_SOURCE})"
        fi
    else
        echo "未探测到 sshd 端口 (ss / sshd -T / sshd 配置文件均无结果)"
    fi

    if [[ ! -t 0 ]]; then
        if [[ -n "${SSHD_PORT}" ]]; then
            validate_ssh_port "${SSHD_PORT}" ||
                die "SSHD_PORT=${SSHD_PORT} 非法或与 ${VLESS_PORT} / ${HOP_START}-${HOP_END} 端口冲突 (有效范围 1-65535)"
            SSHD_PORT="$((10#${SSHD_PORT}))"
            echo "非交互环境: 使用环境变量 SSHD_PORT=${SSHD_PORT}"
            return 0
        fi
        if [[ -n "${hint}" ]]; then
            SSHD_PORT="$((10#${hint}))"
            echo "非交互环境: 未设置 SSHD_PORT, 使用自动探测到的 sshd 端口 ${SSHD_PORT}"
            return 0
        fi
        die "非交互环境未设置 SSHD_PORT 且未探测到 sshd 端口: 请先 export SSHD_PORT=<1-65535 且不与 ${VLESS_PORT} / ${HOP_START}-${HOP_END} 冲突> 后重跑"
    fi

    while true; do
        if [[ -n "${hint}" ]]; then
            if ! read -r -p "请输入 SSH 端口 (1-65535, 直接回车沿用 ${hint}, 不能与 ${VLESS_PORT} 或 ${HOP_START}-${HOP_END} 冲突): " input; then
                die "未读取到 SSH 端口输入"
            fi
            [[ -z "${input}" ]] && input="${hint}"
        else
            if ! read -r -p "请输入 SSH 端口 (1-65535, 必填, 不能与 ${VLESS_PORT} 或 ${HOP_START}-${HOP_END} 冲突): " input; then
                die "未读取到 SSH 端口输入"
            fi
            if [[ -z "${input}" ]]; then
                echo "未探测到 sshd 端口, SSH 端口不能为空, 请手动输入"
                continue
            fi
        fi
        if validate_ssh_port "${input}"; then
            SSHD_PORT="$((10#${input}))"
            break
        fi
        echo "无效端口: ${input} (需为 1-65535 的整数, 且不能与 ${VLESS_PORT} 或 ${HOP_START}-${HOP_END} 冲突)"
    done

    echo "SSH 端口: ${SSHD_PORT}"
}

# 校验服务器实际带宽: 2-125000 的整数 (Mbps); 取 80% 后落在 1-100000 内
validate_bandwidth() {
    local v="${1}"

    [[ "${v}" =~ ^[0-9]{1,7}$ ]] || return 1
    v="$((10#${v}))"
    (( v >= 2 && v <= 125000 )) || return 1
}

# 服务端 Hysteria2 带宽 = 服务器实际带宽的 80% (向下取整, 给 Brutal 留余量)
bandwidth_80_percent() {
    local v="$((10#${1}))"

    echo "$(( v * 80 / 100 ))"
}

# Hysteria2 服务端带宽: 服务器实际带宽 (Mbps), 服务端 up/down 取其 80% (向下取整)
# - 设置了环境变量 HY2_BANDWIDTH: 直接用, 不再询问 (非法则报错退出)
# - 交互执行且未设置: 询问实际带宽, 直接回车沿用默认 300, 输入非法重新询问
# - 非交互且未设置 (如 curl | bash): 使用默认 300, 并提示
HY2_BW_EXAMPLE="HY2_BANDWIDTH=300 bash <(curl -fsSL https://raw.githubusercontent.com/amaury-repo/deploy-sing-box-scripts/main/deploy-sing-box-debian13.sh)"

resolve_bandwidth() {
    local bw="${HY2_BANDWIDTH}"
    local input=""

    if [[ -n "${bw}" ]]; then
        if ! validate_bandwidth "${bw}"; then
            die "HY2_BANDWIDTH=\"${bw}\" 非法 (需为服务器实际带宽, 2-125000 的整数, 单位 Mbps), 请这样执行: ${HY2_BW_EXAMPLE}"
        fi
        echo "使用环境变量 HY2_BANDWIDTH=${bw}"
    elif [[ ! -t 0 ]]; then
        bw="${HY2_DEFAULT_BANDWIDTH}"
        echo "非交互环境未设置 HY2_BANDWIDTH, 使用默认带宽 ${bw} Mbps"
    else
        while true; do
            if ! read -r -p "请输入服务器实际带宽 (Mbps, 直接回车沿用 ${HY2_DEFAULT_BANDWIDTH}): " input; then
                input=""
                echo
            fi
            if [[ -z "${input}" ]]; then
                input="${HY2_DEFAULT_BANDWIDTH}"
            fi
            if validate_bandwidth "${input}"; then
                bw="${input}"
                break
            fi
            echo "无效带宽: ${input} (需为 2-125000 的整数, 单位 Mbps)"
        done
    fi

    bw="$((10#${bw}))"
    HY2_BANDWIDTH="${bw}"
    HY2_UP_MBPS="$(bandwidth_80_percent "${bw}")"
    HY2_DOWN_MBPS="${HY2_UP_MBPS}"
    echo "Hysteria2 服务端带宽: ${HY2_UP_MBPS}/${HY2_DOWN_MBPS} Mbps (服务器实际带宽 ${bw} Mbps 的 80%)"
}

# 探测主机防火墙: 同时识别 nft inet filter, 脚本管理的 inet singbox_fw, ufw 与 firewalld, 避免误报"默认放行"
# 结果写入 FW_STATE 与 FW_MSG
#   FW_STATE=drop   有默认拒绝策略, 或有 ufw / firewalld 在管 (需人工确认放行)
#   FW_STATE=accept 有 nft inet filter 但 input 不是 drop
#   FW_STATE=none   三类都没检测到
detect_firewall() {
    local ufw_active="false"
    local firewalld_active="false"
    local nft_policy=""
    local managed_policy=""
    local parts=""

    FW_STATE="none"
    FW_MSG=""
    FW_MANAGED="false"

    if command -v ufw >/dev/null 2>&1 &&
        ufw status 2>/dev/null | grep -qi '^Status: active'; then
        ufw_active="true"
    fi

    if command -v firewall-cmd >/dev/null 2>&1 &&
        firewall-cmd --state 2>/dev/null | grep -qx 'running'; then
        firewalld_active="true"
    fi

    if command -v nft >/dev/null 2>&1 &&
        nft list table inet filter >/dev/null 2>&1; then
        nft_policy="$(
            nft list chain inet filter input 2>/dev/null |
                sed -n 's/.*policy \([a-z]*\).*/\1/p' |
                head -n 1 || true
        )"
    fi

    if command -v nft >/dev/null 2>&1 &&
        nft list table inet singbox_fw >/dev/null 2>&1; then
        FW_MANAGED="true"
        managed_policy="$(
            nft list chain inet singbox_fw input 2>/dev/null |
                sed -n 's/.*policy \([a-z]*\).*/\1/p' |
                head -n 1 || true
        )"
    fi

    if [[ "${ufw_active}" == "true" ]]; then
        parts="${parts}ufw 已启用; "
    fi

    if [[ "${firewalld_active}" == "true" ]]; then
        parts="${parts}firewalld 运行中; "
    fi

    if [[ -n "${nft_policy}" ]]; then
        parts="${parts}nft inet filter input policy=${nft_policy}; "
    fi

    if [[ -n "${managed_policy}" ]]; then
        parts="${parts}nft inet singbox_fw input policy=${managed_policy}; "
    fi

    FW_MSG="${parts%; }"

    if [[ "${ufw_active}" == "true" || "${firewalld_active}" == "true" || "${nft_policy}" == "drop" || "${managed_policy}" == "drop" ]]; then
        FW_STATE="drop"
    elif [[ -n "${nft_policy}" ]]; then
        FW_STATE="accept"
    else
        FW_STATE="none"
    fi
}

# 从 base64url (无填充) 解码为 32 字节十六进制, 长度不符返回失败
b64url_to_hex() {
    local s="${1}" h
    [[ "${s}" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
    s="${s//-/+}"
    s="${s//_//}"
    case $(( ${#s} % 4 )) in
        0) ;;
        2) s="${s}==" ;;
        3) s="${s}=" ;;
        *) return 1 ;;
    esac
    h="$(printf '%s' "${s}" | base64 -d 2>/dev/null | od -An -tx1 | tr -d ' \n')" || return 1
    [[ ${#h} -eq 64 ]] || return 1
    printf '%s' "${h}"
}

# 由 Reality 私钥 (base64url, 32 字节) 推导公钥, 用于重复执行时复用私钥
reality_public_key() {
    local priv="${1}" rawhex derhex tmp pub
    [[ "${priv}" =~ ^[A-Za-z0-9_-]{43}$ ]] || return 1
    rawhex="$(b64url_to_hex "${priv}")" || return 1
    derhex="302e020100300506032b656e04220420${rawhex}"
    tmp="$(mktemp)"
    if ! printf '%b' "$(printf '%s' "${derhex}" | sed 's/../\\x&/g')" > "${tmp}.der"; then
        rm -f "${tmp}.der" "${tmp}.pub"
        return 1
    fi
    if ! openssl pkey -inform DER -in "${tmp}.der" -pubout -outform DER -out "${tmp}.pub" 2>/dev/null; then
        rm -f "${tmp}.der" "${tmp}.pub"
        return 1
    fi
    pub="$(tail -c 32 "${tmp}.pub" | base64 | tr '+/' '-_' | tr -d '=\n')"
    rm -f "${tmp}.der" "${tmp}.pub"
    [[ ${#pub} -eq 43 ]] || return 1
    printf '%s' "${pub}"
}

is_valid_uuid() {
    [[ "${1}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

is_valid_short_id() {
    local s="${1}"
    [[ "${s}" =~ ^[0-9a-fA-F]+$ ]] && (( ${#s} % 2 == 0 && ${#s} >= 2 && ${#s} <= 16 ))
}

is_valid_secret() {
    local s="${1}"
    [[ -n "${s}" && "${s}" != *'"'* && "${s}" != *'\'* && "${s}" != *[[:space:]]* ]]
}

# apt 源是否指向 Debian 13: 命中 trixie / debian 13 / stable 之一即通过.
# 只用固定字符串和 POSIX 字符类 [[:space:]], 不写 [[:space:]-/] 这类字符范围:
# GNU grep 会把字符类与 / 当成范围, 直接报 grep: Invalid range end (随版本/locale 变化)
apt_sources_is_trixie() {
    grep -qiE 'trixie|debian(-|_|/| )?13|(^|[[:space:]])stable($|[[:space:]]|/|-)' <<< "${1}"
}

# 读取 apt 源文本: 去掉 # 开头的注释行, 避免注释里的示例代号干扰判定
apt_sources_text() {
    grep -hvE '^[[:space:]]*#' "$@" 2>/dev/null || true
}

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

# 架构: 官方源只提供 amd64 / arm64
ARCH="$(dpkg --print-architecture 2>/dev/null || true)"
case "${ARCH}" in
    amd64 | arm64) ;;
    *) die "仅支持 amd64 / arm64 架构, 当前为 ${ARCH:-未知}" ;;
esac

# systemd 必须可用; nft / ip / tc 来自软件包, 留到第 2 步安装后再校验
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

# Hysteria2 服务端带宽无法自动探测: 先问服务器实际带宽 (默认 300), 或由环境变量 HY2_BANDWIDTH 跳过询问,
# 服务端 up/down 取其 80%; 放在 SSH 端口询问之前
log "确认 Hysteria2 服务端带宽"
resolve_bandwidth

# 部署开始时先确认 SSH 端口, 后面写入防火墙放行规则和结尾连接提示
log "确认 SSH 端口"
prompt_ssh_port

# apt 源必须是 Debian 13 (trixie), 且不能混入 Ubuntu 条目; 脚本不改写软件源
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

SOURCES_TEXT="$(apt_sources_text "${SOURCES_FILES[@]}")"

if grep -qiE 'ubuntu\.com|jammy|noble' <<< "${SOURCES_TEXT}"; then
    die "apt 源混有 Ubuntu 条目, 请先清理后再部署"
fi

if grep -qiE 'bookworm' <<< "${SOURCES_TEXT}"; then
    die "apt 源仍指向 bookworm, 请先改成 Debian 13 (trixie)"
fi

# 部分 Debian 13 镜像的 Suites 写成 stable (不带代号), 不能只认 trixie;
# Ubuntu 与 bookworm 已在上面拒绝, 这里只要求命中 trixie / debian 13 / stable 之一
if ! apt_sources_is_trixie "${SOURCES_TEXT}"; then
    die "apt 源未指向 Debian 13 (trixie), 请先确认软件源"
fi

echo "apt 源已确认指向 Debian 13 (trixie)"


# ============================================================
# 2. 安装基础依赖
# ============================================================

log "安装基础依赖"

export DEBIAN_FRONTEND=noninteractive

APT_OPTS=()
if [[ "${APT_FORCE_IPV4}" == "true" ]]; then
    # 双栈主机 apt 源与镜像走 IPv6 偶有超时, 安装阶段强制 IPv4 更稳
    APT_OPTS=(-o Acquire::ForceIPv4=true)
fi

apt_get() {
    apt-get ${APT_OPTS[@]+"${APT_OPTS[@]}"} "$@"
}

# apt 源已在第 1 步校验指向 trixie, 这里不重写源, 只更新索引
apt_get update

apt_get install -y \
    curl \
    ca-certificates \
    openssl \
    nftables \
    iproute2 \
    procps

# Debian 13 最小化镜像默认没有 nftables / iproute2, 装完再统一校验
for cmd in curl nft ip tc ss sysctl openssl; do
    command -v "${cmd}" >/dev/null ||
        die "依赖安装后仍缺少命令: ${cmd}"
done

# 安装 nftables 时可能启动 nftables.service 并加载 /etc/nftables.conf;
# 下一节会按本次 SSH 端口重写 /etc/nftables.conf 并启用 nftables.service
if systemctl is-active --quiet nftables 2>/dev/null; then
    echo "nftables.service 已随安装启动, 下一节将重写 /etc/nftables.conf"
fi


# ============================================================
# 3. 主机防火墙 (nftables, 入站默认拒绝)
# ============================================================

log "配置主机防火墙 (入站默认拒绝)"

# 检查当前 sshd 实际监听端口: 若与交互输入不一致, 额外把现有端口一并放行, 避免改 sshd 前失联
SSHD_LISTEN_PORTS="$(
    ss -lntp 2>/dev/null |
        awk '/"sshd"/ {print $4}' |
        sed 's/.*://' |
        grep -E '^[0-9]+$' |
        sort -nu |
        tr '\n' ' ' || true
)"
SSHD_OTHER_PORTS=""
SSH_EXTRA_RULES=""

for p in ${SSHD_LISTEN_PORTS}; do
    [[ "${p}" == "${SSHD_PORT}" ]] && continue
    SSHD_OTHER_PORTS="${SSHD_OTHER_PORTS} ${p}"
    SSH_EXTRA_RULES="${SSH_EXTRA_RULES}        tcp dport ${p} accept"$'\n'
done

if [[ -n "${SSHD_OTHER_PORTS}" ]]; then
    warn "sshd 当前还监听 ${SSHD_OTHER_PORTS# }, 与填写的 SSH 端口 ${SSHD_PORT} 不一致; 防火墙会一并放行以免断连, 请尽快把 sshd 改到 ${SSHD_PORT} 后重跑脚本收紧"
elif [[ -z "${SSHD_LISTEN_PORTS// /}" ]]; then
    warn "未检测到 sshd 监听端口, 防火墙只放行填写的 SSH 端口 ${SSHD_PORT}; 请确认 sshd 确实使用该端口"
else
    echo "sshd 当前监听端口: ${SSHD_LISTEN_PORTS% } (与填写一致)"
fi

# 若已有 ufw / firewalld 在管, 沿用它们追加放行规则; 否则由脚本管理 /etc/nftables.conf
FIREWALL_MODE="nftables"
if command -v ufw >/dev/null 2>&1 &&
    ufw status 2>/dev/null | grep -qi '^Status: active'; then
    FIREWALL_MODE="ufw"
elif command -v firewall-cmd >/dev/null 2>&1 &&
    firewall-cmd --state 2>/dev/null | grep -qx 'running'; then
    FIREWALL_MODE="firewalld"
fi

case "${FIREWALL_MODE}" in
    ufw)
        ufw allow "${SSHD_PORT}/tcp" || die "ufw 放行 SSH 端口 ${SSHD_PORT}/tcp 失败"
        ufw allow "${VLESS_PORT}/tcp" || die "ufw 放行 ${VLESS_PORT}/tcp 失败"
        ufw allow "${HY2_PORT}/udp" || die "ufw 放行 ${HY2_PORT}/udp 失败"
        ufw allow "${HOP_START}:${HOP_END}/udp" || die "ufw 放行 ${HOP_START}:${HOP_END}/udp 失败"
        for p in ${SSHD_LISTEN_PORTS}; do
            [[ "${p}" == "${SSHD_PORT}" ]] && continue
            ufw allow "${p}/tcp" || warn "ufw 放行额外 sshd 端口 ${p}/tcp 失败"
        done
        echo "已通过 ufw 放行: TCP ${SSHD_PORT}, TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
        ;;
    firewalld)
        FIREWALL_PORTS=("${SSHD_PORT}/tcp" "${VLESS_PORT}/tcp" "${HY2_PORT}/udp" "${HOP_START}-${HOP_END}/udp")
        for p in ${SSHD_LISTEN_PORTS}; do
            [[ "${p}" == "${SSHD_PORT}" ]] && continue
            FIREWALL_PORTS+=("${p}/tcp")
        done
        for item in "${FIREWALL_PORTS[@]}"; do
            firewall-cmd --permanent --add-port="${item}" >/dev/null ||
                die "firewalld 添加端口 ${item} 失败"
        done
        firewall-cmd --reload || die "firewalld 重载失败"
        echo "已通过 firewalld 放行: TCP ${SSHD_PORT}, TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
        ;;
    *)
        NFT_TMP="/etc/nftables.conf.tmp"
        cat > "${NFT_TMP}" <<EOF
#!/usr/sbin/nft -f

# 由 deploy-sing-box-debian13.sh 生成
# 主机层防火墙: 入站默认拒绝, 只放行 SSH 与 sing-box 所需端口
# 不写 flush ruleset: nftables.service 启动时只补充本表, 不会清掉端口跳跃表 inet singbox_hy2hop
table inet singbox_fw
delete table inet singbox_fw

table inet singbox_fw {
    chain input {
        type filter hook input priority filter; policy drop;

        iifname "lo" accept
        ct state established,related accept
        ct state invalid drop

        icmp type { destination-unreachable, time-exceeded, parameter-problem, echo-request } accept
        icmpv6 type { destination-unreachable, packet-too-big, time-exceeded, parameter-problem, echo-request, echo-reply, nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert } accept

        # SSH: 交互输入的端口, 以及当前 sshd 仍在监听的额外端口
        tcp dport ${SSHD_PORT} accept
${SSH_EXTRA_RULES}
        # sing-box: VLESS TCP ${VLESS_PORT}, Hysteria2 UDP ${HY2_PORT}, 端口跳跃 UDP ${HOP_START}-${HOP_END}
        # 跳跃段必须在 filter 表放行, 否则会被主机防火墙挡在 NAT 转发之前
        tcp dport ${VLESS_PORT} accept
        udp dport ${HY2_PORT} accept
        udp dport ${HOP_START}-${HOP_END} accept
    }
}
EOF
        nft -c -f "${NFT_TMP}" || {
            rm -f "${NFT_TMP}"
            die "nftables 防火墙规则语法校验失败, 未替换 /etc/nftables.conf"
        }
        mv -f "${NFT_TMP}" /etc/nftables.conf
        chmod 0644 /etc/nftables.conf

        systemctl enable nftables.service >/dev/null 2>&1 ||
            die "无法启用 nftables.service"
        systemctl restart nftables.service ||
            die "nftables.service 启动失败, 请手工检查 /etc/nftables.conf"
        nft list table inet singbox_fw >/dev/null 2>&1 ||
            die "nftables 防火墙表 inet singbox_fw 未生效"
        echo "已启用 nftables 主机防火墙 inet singbox_fw (默认拒绝入站)"
        echo "放行: TCP ${SSHD_PORT} (SSH), TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
        ;;
esac


# ============================================================
# 4. 端口检查
# ============================================================

log "检查端口占用"

# 重复执行时先停掉本机已有的 sing-box 与端口跳跃服务, 释放 443 与跳跃端口段,
# 后续沿用现有连接凭据 (config.json 有效时), 只重新安装/重启 sing-box 并重写配置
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
# 5. 获取公网 IPv4 并确认出口网卡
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

# 出口网卡必须能和公网 IPv4 对上, 确认不了就停止, 避免写错 NAT 规则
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

# ---------- 读取网卡判断部署分支: 有公网 IPv6 走双栈分支, 没有走纯 IPv4 分支 ----------
# 判断只依赖网卡上的全局单播 IPv6 地址, 不用外部 curl 探测决定分支;
# 出口探测 (curl -6) 只用于拿到地址之后补充校验出站, 失败仅告警不改变分支

log "检测公网 IPv6 与部署分支"

# 校验公网单播 IPv6: 只接受十六进制写法, 展开成 8 组后要求落在 2000::/3,
# 并排除 2001:db8::/32 与 3fff::/20 文档段, 2002::/16 (6to4)
is_public_ipv6() {
    local ip="${1}"
    local left right part
    local -a lparts=() rparts=() full=()
    local i g1 g2

    [[ "${ip}" =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ "${ip}" != *:::* ]] || return 1
    # 单个冒号不能出现在开头或结尾 (:: 除外)
    [[ "${ip}" != :* || "${ip}" == ::* ]] || return 1
    [[ "${ip}" != *: || "${ip}" == *:: ]] || return 1

    if [[ "${ip}" == *::* ]]; then
        left="${ip%%::*}"
        right="${ip#*::}"
        [[ "${right}" == *::* ]] && return 1
    else
        left="${ip}"
        right=""
    fi

    if [[ -n "${left}" ]]; then
        IFS=':' read -r -a lparts <<< "${left}"
    fi

    if [[ -n "${right}" ]]; then
        IFS=':' read -r -a rparts <<< "${right}"
    fi

    for part in ${lparts[@]+"${lparts[@]}"} ${rparts[@]+"${rparts[@]}"}; do
        [[ "${part}" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
    done

    if [[ "${ip}" == *::* ]]; then
        (( ${#lparts[@]} + ${#rparts[@]} <= 7 )) || return 1
    else
        (( ${#lparts[@]} == 8 )) || return 1
    fi

    for part in ${lparts[@]+"${lparts[@]}"}; do
        full+=("${part}")
    done

    if [[ "${ip}" == *::* ]]; then
        for (( i = 0; i < 8 - ${#lparts[@]} - ${#rparts[@]}; i++ )); do
            full+=("0")
        done
    fi

    for part in ${rparts[@]+"${rparts[@]}"}; do
        full+=("${part}")
    done

    (( ${#full[@]} == 8 )) || return 1

    g1=$(( 16#${full[0]} ))
    g2=$(( 16#${full[1]} ))

    # 2000::/3 公网单播
    (( g1 >= 0x2000 && g1 <= 0x3fff )) || return 1
    # 2001:db8::/32 文档段
    (( g1 == 0x2001 && g2 == 0x0db8 )) && return 1
    # 2002::/16 6to4
    (( g1 == 0x2002 )) && return 1
    # 3fff::/20 文档段
    (( g1 == 0x3fff && g2 <= 0x0fff )) && return 1

    return 0
}

HAS_IPV6="false"
PUBLIC_IPV6=""
LISTEN_ADDR="0.0.0.0"

# IPv6 出口网卡优先取 v6 默认路由, 没有就沿用 IPv4 出口网卡
V6_DEV="$(
    ip -6 route show default 2>/dev/null |
    awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true
)"
[[ -n "${V6_DEV}" ]] || V6_DEV="${IFACE}"

if [[ "${V6_DEV}" != "${IFACE}" ]]; then
    warn "IPv6 出口网卡 ${V6_DEV} 与 IPv4 出口网卡 ${IFACE} 不同, 端口跳跃规则仍按 ${IFACE} 编写"
fi

# 只取全局地址: scope global 已排除 fe80::/10 link-local;
# temporary (隐私扩展) / deprecated / tentative / dadfailed 一并跳过
V6_CANDIDATES="$(
    ip -6 -o addr show dev "${V6_DEV}" scope global 2>/dev/null |
    awk '
        $0 ~ /(temporary|deprecated|tentative|dadfailed)/ { next }
        {
            for (i = 1; i <= NF; i++) {
                if ($i == "inet6") { print $(i+1); break }
            }
        }' |
    cut -d/ -f1 || true
)"

while IFS= read -r V6_CAND; do
    [[ -n "${V6_CAND}" ]] || continue
    if is_public_ipv6 "${V6_CAND}"; then
        PUBLIC_IPV6="${V6_CAND}"
        break
    fi
done <<< "${V6_CANDIDATES}"

if [[ -z "${PUBLIC_IPV6}" ]]; then
    if [[ -n "${V6_CANDIDATES}" ]]; then
        warn "网卡 ${V6_DEV} 上的 IPv6 地址都不是公网单播 ($(tr '\n' ' ' <<< "${V6_CANDIDATES}")), 走纯 IPv4 分支"
    else
        echo "网卡 ${V6_DEV} 上没有公网 IPv6 地址, 走纯 IPv4 分支 (入站监听 0.0.0.0, 不生成 IPv6 节点)"
    fi
else
    echo "公网 IPv6: ${PUBLIC_IPV6} (网卡 ${V6_DEV}), 走双栈分支 (入站监听 ::, 生成 -v6 节点)"

    # curl -6 校验出口: 拿不到只提示, 不阻止 v6 入站
    V6_EGRESS="$(curl -6fsS --connect-timeout 5 --max-time 10 https://api6.ipify.org 2>/dev/null || true)"

    if [[ -z "${V6_EGRESS}" ]]; then
        warn "curl -6 未取得公网 IPv6 出口地址 (v6 出站可能不通), 仍按双栈部署, 客户端 v6 入口可用性请自行验证"
    elif [[ "${V6_EGRESS}" == "${PUBLIC_IPV6}" ]]; then
        echo "IPv6 出口校验通过: ${V6_EGRESS}"
    else
        warn "IPv6 出站地址 ${V6_EGRESS} 与本机地址 ${PUBLIC_IPV6} 不同, 客户端 v6 入口仍写本机地址, 入站是否可达请自行验证"
    fi

    HAS_IPV6="true"
    LISTEN_ADDR="::"
    echo "部署分支: 双栈 (IPv4 + IPv6)"
fi

if [[ "${HAS_IPV6}" != "true" ]]; then
    echo "部署分支: 纯 IPv4"
fi


# ============================================================
# 6. 安装官方 sing-box
# ============================================================

log "安装 sing-box 官方稳定版"

install -d -m 0755 /etc/apt/keyrings

if [[ ! -s /etc/apt/keyrings/sagernet.asc ]]; then
    KEY_TMP="$(mktemp /etc/apt/keyrings/sagernet.asc.XXXXXX)"
    # 与 APT_FORCE_IPV4 一致: 拉签名密钥固定走 IPv4
    if ! curl -4fsSL --connect-timeout 10 --max-time 30 --retry 3 \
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

apt_get update
apt_get install -y sing-box

command -v sing-box >/dev/null ||
    die "sing-box 安装失败"

sing-box version | head -n 1 || true

# 官方单元自带的安全项(NoNewPrivileges / ProtectSystem / PrivateTmp 等)保持原样,
# 这里只做两件事: 改成官方 sing-box 用户, 以及补上 443 绑定所需的能力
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
# 不用 root 运行: 改用官方 sing-box 用户, 静态用户因此关闭 DynamicUser
User=sing-box
Group=sing-box
DynamicUser=no
EOF

systemctl daemon-reload


# ============================================================
# 7. 生成认证信息
# ============================================================

log "加载或生成连接凭据"

install -d -m 0700 "${CONFIG_DIR}" "${CERT_DIR}"

# 重复执行时沿用已有 config.json 里的连接凭据, 不重新生成, 客户端无需修改;
# 只有文件缺失或字段读不出/非法时才重新生成缺少的那一项
CRED_CHANGED="false"
CONFIG_FILE="${CONFIG_DIR}/config.json"

UUID=""
PRIVATE_KEY=""
PUBLIC_KEY=""
SHORT_ID=""
HY2_PASSWORD=""
OBFS_PASSWORD=""

if [[ -r "${CONFIG_FILE}" ]]; then
    EXISTING_UUID="$(grep -oE '"uuid"[[:space:]]*:[[:space:]]*"[^"]*"' "${CONFIG_FILE}" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*"//; s/"$//' || true)"
    EXISTING_PRIVATE_KEY="$(grep -oE '"private_key"[[:space:]]*:[[:space:]]*"[^"]*"' "${CONFIG_FILE}" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*"//; s/"$//' || true)"
    EXISTING_SHORT_ID="$(grep -oE '"short_id"[[:space:]]*:[[:space:]]*\[[[:space:]]*"[^"]*"' "${CONFIG_FILE}" 2>/dev/null | head -n 1 | sed 's/^.*"\([^"]*\)"$/\1/' || true)"
    EXISTING_PASSWORDS=()
    mapfile -t EXISTING_PASSWORDS < <(grep -oE '"password"[[:space:]]*:[[:space:]]*"[^"]*"' "${CONFIG_FILE}" 2>/dev/null | sed 's/^[^:]*:[[:space:]]*"//; s/"$//' || true)

    if is_valid_uuid "${EXISTING_UUID}"; then
        UUID="${EXISTING_UUID}"
    fi
    if [[ "${EXISTING_PRIVATE_KEY}" =~ ^[A-Za-z0-9_-]{43}$ ]]; then
        if DERIVED_PUBLIC_KEY="$(reality_public_key "${EXISTING_PRIVATE_KEY}" 2>/dev/null)"; then
            PRIVATE_KEY="${EXISTING_PRIVATE_KEY}"
            PUBLIC_KEY="${DERIVED_PUBLIC_KEY}"
        fi
    fi
    if is_valid_short_id "${EXISTING_SHORT_ID}"; then
        SHORT_ID="${EXISTING_SHORT_ID}"
    fi
    if (( ${#EXISTING_PASSWORDS[@]} == 2 )) &&
        is_valid_secret "${EXISTING_PASSWORDS[0]}" &&
        is_valid_secret "${EXISTING_PASSWORDS[1]}"; then
        HY2_PASSWORD="${EXISTING_PASSWORDS[0]}"
        OBFS_PASSWORD="${EXISTING_PASSWORDS[1]}"
    fi
fi

if [[ -z "${UUID}" ]]; then
    UUID="$(cat /proc/sys/kernel/random/uuid)"
    CRED_CHANGED="true"
    echo "未找到可用的 VLESS UUID, 已重新生成"
fi

if [[ -z "${PRIVATE_KEY}" ]]; then
    REALITY_KEYS="$(sing-box generate reality-keypair)"
    PRIVATE_KEY="$(
        awk '/PrivateKey:/ {print $2}' <<< "${REALITY_KEYS}"
    )"
    PUBLIC_KEY="$(
        awk '/PublicKey:/ {print $2}' <<< "${REALITY_KEYS}"
    )"
    [[ -n "${PRIVATE_KEY}" && -n "${PUBLIC_KEY}" ]] ||
        die "Reality 密钥生成失败"
    CRED_CHANGED="true"
    echo "未找到可用的 Reality 密钥, 已重新生成"
fi

if [[ -z "${SHORT_ID}" ]]; then
    SHORT_ID="$(openssl rand -hex 8)"
    CRED_CHANGED="true"
    echo "未找到可用的 Reality short-id, 已重新生成"
fi

if [[ -z "${HY2_PASSWORD}" || -z "${OBFS_PASSWORD}" ]]; then
    if [[ -z "${HY2_PASSWORD}" ]]; then
        HY2_PASSWORD="$(openssl rand -hex 24)"
    fi
    if [[ -z "${OBFS_PASSWORD}" ]]; then
        OBFS_PASSWORD="$(openssl rand -hex 24)"
    fi
    CRED_CHANGED="true"
    echo "未找到可用的 Hysteria2 密码 / obfs 密码, 已重新生成"
fi

if [[ "${CRED_CHANGED}" == "true" ]]; then
    warn "连接凭据有新增/重新生成, 客户端需要更新配置"
else
    echo "沿用现有连接凭据 (UUID / Reality 密钥 / short-id / Hysteria2 密码)"
fi

# ============================================================
# 8. 生成 Hysteria2 自签名证书
# ============================================================

log "检查 Hysteria2 TLS 证书"

CERT_FILE="${CERT_DIR}/server.crt"
KEY_FILE="${CERT_DIR}/server.key"

if [[ -s "${CERT_FILE}" && -s "${KEY_FILE}" ]] &&
    openssl x509 -in "${CERT_FILE}" -noout -checkend 2592000 >/dev/null 2>&1 &&
    openssl x509 -in "${CERT_FILE}" -noout -checkhost "${HY2_SNI}" 2>/dev/null | grep -q ' does match ' &&
    diff <(openssl x509 -in "${CERT_FILE}" -pubkey -noout 2>/dev/null) \
         <(openssl pkey -in "${KEY_FILE}" -pubout 2>/dev/null) >/dev/null 2>&1; then
    echo "沿用现有 Hysteria2 证书 (至少还有 30 天有效期, 客户端 fingerprint 不变)"
else
    echo "未找到可用的 Hysteria2 证书 (缺失/临期/与私钥不匹配), 重新生成"
    openssl req -x509 -newkey ec \
        -pkeyopt ec_paramgen_curve:P-256 \
        -nodes \
        -keyout "${KEY_FILE}" \
        -out "${CERT_FILE}" \
        -days 3650 \
        -subj "/CN=${HY2_SNI}" \
        -addext "subjectAltName=DNS:${HY2_SNI}"
    CRED_CHANGED="true"
fi

chmod 0600 "${KEY_FILE}"
chmod 0644 "${CERT_FILE}"

if [[ "${CRED_CHANGED}" == "true" ]]; then
    warn "连接参数有变化 (凭据或证书重新生成过), 客户端需要更新配置: ${CLIENT_FILE}"
else
    echo "连接参数未变, 客户端无需修改"
fi

# ============================================================
# 9. 生成 sing-box 配置
# ============================================================

log "生成 sing-box 服务端配置"

if [[ "${HAS_IPV6}" == "true" ]]; then
    # "::" 默认双栈: Linux 在 net.ipv6.bindv6only=0 时同时接受 IPv4 与 IPv6 连接
    BINDV6ONLY="$(sysctl -n net.ipv6.bindv6only 2>/dev/null || echo 0)"
    if [[ "${BINDV6ONLY}" != "0" ]]; then
        warn "net.ipv6.bindv6only=${BINDV6ONLY}, 监听 ${LISTEN_ADDR} 将只接受 IPv6; 请先 sysctl -w net.ipv6.bindv6only=0 再重跑本脚本"
    fi
    echo "入站监听地址: ${LISTEN_ADDR} (IPv4 + IPv6 双栈)"
else
    echo "入站监听地址: ${LISTEN_ADDR} (仅 IPv4)"
fi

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
      "listen": "${LISTEN_ADDR}",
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
      "listen": "${LISTEN_ADDR}",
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
# 10. BBR + FQ + TCP/UDP 缓冲区优化
# ============================================================

log "配置内核参数"

# Debian 13 上 BBR / FQ 多为模块, 先加载再写 sysctl
modprobe tcp_bbr 2>/dev/null || true
modprobe sch_fq 2>/dev/null || true

cat > /etc/sysctl.d/99-sing-box.conf <<'EOF'
# BBR + FQ
net.core.default_qdisc=fq

# TCP / UDP 缓冲区上限(16 MiB)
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

# default_qdisc 只是默认值, 实际网卡队列才算数
IFACE_QDISC="$(
    tc qdisc show dev "${IFACE}" 2>/dev/null |
    awk 'NR==1 {print $2}' || true
)"

# default_qdisc=fq 但出口网卡队列尚未跟上时, 立即把网卡队列换成 fq;
# tc 缺失或执行失败只告警, 不退出部署
if [[ "${CURRENT_QDISC}" == "fq" && "${IFACE_QDISC}" != "fq" ]]; then
    log "将网卡 ${IFACE} 队列切换为 fq"
    if ! command -v tc >/dev/null 2>&1; then
        warn "未找到 tc 命令, 跳过把网卡 ${IFACE} 队列切换为 fq (当前队列=${IFACE_QDISC:-未知})"
    elif ! TC_ERR="$(tc qdisc replace dev "${IFACE}" root fq 2>&1)"; then
        warn "网卡 ${IFACE} 队列切换为 fq 失败: ${TC_ERR:-未知错误} (当前队列=${IFACE_QDISC:-未知})"
    else
        IFACE_QDISC="$(
            tc qdisc show dev "${IFACE}" 2>/dev/null |
            awk 'NR==1 {print $2}' || true
        )"
    fi
fi

# 重启后网卡队列不会自动跟随 default_qdisc, 用一个小 oneshot unit 在开机后重新套用 fq;
# unit 里写部署时确认的出口网卡名, 启动时最多重试 15 秒等网卡就绪
FQ_UNIT=/etc/systemd/system/sing-box-fq.service
if [[ "${IFACE_QDISC}" == "fq" ]]; then
    TC_BIN="$(command -v tc || true)"
    cat > "${FQ_UNIT}" <<EOF
[Unit]
Description=Set fq qdisc on ${IFACE} for BBR
Wants=network-online.target
After=network-online.target systemd-sysctl.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do ${TC_BIN} qdisc replace dev ${IFACE} root fq && exit 0; sleep 1; done; exit 1'

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true

    if systemctl enable sing-box-fq >/dev/null 2>&1; then
        echo "sing-box-fq.service 已启用, 开机后会对网卡 ${IFACE} 重新套用 fq"
    else
        warn "sing-box-fq.service 启用失败, 重启后需手动执行 tc qdisc replace dev ${IFACE} root fq"
    fi

    if ! systemctl restart sing-box-fq >/dev/null 2>&1; then
        warn "sing-box-fq.service 启动失败 (不影响本次已切换的网卡队列, 重启后请检查该单元)"
    fi
elif [[ -e "${FQ_UNIT}" ]]; then
    warn "网卡 ${IFACE} 队列不是 fq, 未写入 ${FQ_UNIT}"
fi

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

# inet 表天然同时覆盖 IPv4 与 IPv6; 规则只匹配入接口与 UDP 端口段, 不写 ip/ip6 地址,
# 所以 v4 与 v6 进来的跳跃端口都会被 redirect 到 ${HY2_PORT}
cat > "${CONFIG_DIR}/hy2-hop.nft" <<EOF
table inet singbox_hy2hop {
  chain prerouting {
    type nat hook prerouting priority dstnat; policy accept;
    iifname "${IFACE}" udp dport ${HOP_START}-${HOP_END} redirect to :${HY2_PORT}
  }
}
EOF

# 只做语法检查, 不动任何现有规则
nft -c -f "${CONFIG_DIR}/hy2-hop.nft"

if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    warn "已存在 singbox_hy2hop 表, 启动时会先清理再按当前规则重建"
fi

cat > /usr/local/sbin/sing-box-hop-up <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail

# 首次安装, 规则更新, 异常残留都走同一条路径:
# 先删旧表再按当前规则文件重建, 避免多条 prerouting 规则叠加
if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    nft delete table inet singbox_hy2hop
fi

nft -f "${CONFIG_DIR}/hy2-hop.nft"
EOF

cat > /usr/local/sbin/sing-box-hop-down <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# 服务停止时把表删掉, 避免旧规则继续劫持 UDP 端口段
nft delete table inet singbox_hy2hop 2>/dev/null || true
EOF

chmod 0755 \
    /usr/local/sbin/sing-box-hop-up \
    /usr/local/sbin/sing-box-hop-down

# 独立 systemd 服务, 负责开机恢复与停止清理 NAT 规则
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

log "生成 Mihomo YAML 节点"

CERT_FP="$(
    openssl x509 -noout -fingerprint -sha256 \
    -inform pem -in "${CERT_DIR}/server.crt" |
    cut -d= -f2
)"

# 节点名保留 🇸🇬 前缀: v4 用原名, v6 加 -v6 后缀; mihomo 里 IPv6 server 必须加引号
CLIENT_TMP="${CLIENT_FILE}.tmp"
install -m 0600 /dev/null "${CLIENT_TMP}"

cat > "${CLIENT_TMP}" <<EOF
proxies:
  - {name: '🇸🇬 vless', type: vless, server: ${PUBLIC_IP}, port: ${VLESS_PORT}, uuid: ${UUID}, network: tcp, udp: true, tls: true, flow: xtls-rprx-vision, servername: ${VLESS_SNI}, client-fingerprint: chrome, reality-opts: {public-key: ${PUBLIC_KEY}, short-id: ${SHORT_ID}}}
  - {name: '🇸🇬 hysteria2', type: hysteria2, server: ${PUBLIC_IP}, port: ${HY2_PORT}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
  - {name: '🇸🇬 hysteria2-hop', type: hysteria2, server: ${PUBLIC_IP}, port: ${HY2_PORT}, ports: ${HOP_START}-${HOP_END}, hop-interval: ${HOP_INTERVAL}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
EOF

if [[ "${HAS_IPV6}" == "true" ]]; then
    cat >> "${CLIENT_TMP}" <<EOF
  - {name: '🇸🇬 vless-v6', type: vless, server: "${PUBLIC_IPV6}", port: ${VLESS_PORT}, uuid: ${UUID}, network: tcp, udp: true, tls: true, flow: xtls-rprx-vision, servername: ${VLESS_SNI}, client-fingerprint: chrome, reality-opts: {public-key: ${PUBLIC_KEY}, short-id: ${SHORT_ID}}}
  - {name: '🇸🇬 hysteria2-v6', type: hysteria2, server: "${PUBLIC_IPV6}", port: ${HY2_PORT}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
  - {name: '🇸🇬 hysteria2-hop-v6', type: hysteria2, server: "${PUBLIC_IPV6}", port: ${HY2_PORT}, ports: ${HOP_START}-${HOP_END}, hop-interval: ${HOP_INTERVAL}, password: ${HY2_PASSWORD}, up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}, obfs: salamander, obfs-password: ${OBFS_PASSWORD}, sni: ${HY2_SNI}, skip-cert-verify: true, fingerprint: ${CERT_FP}, alpn: [h3]}
EOF
fi

# 内容完全一致时不重写, 避免无谓改动客户端文件
CLIENT_UPDATED="false"
if [[ -f "${CLIENT_FILE}" ]] && cmp -s "${CLIENT_FILE}" "${CLIENT_TMP}"; then
    rm -f "${CLIENT_TMP}"
    echo "客户端配置内容未变化: ${CLIENT_FILE}"
else
    mv -f "${CLIENT_TMP}" "${CLIENT_FILE}"
    chmod 0600 "${CLIENT_FILE}"
    CLIENT_UPDATED="true"
fi

# ============================================================
# 13. 启动前校验
# ============================================================

log "启动前校验"

CONFIG_FILE="${CONFIG_DIR}/config.json"

# 降权运行后, 配置与私钥必须归 sing-box 所有, 否则服务读不到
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

# Reality 密钥完整性: 配置里的私钥, 公钥, short_id 必须与生成值一致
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

# journald 限总量, 保证失败时 journalctl 仍有内容可看
install -d -m 0755 /etc/systemd/journald.conf.d

cat > /etc/systemd/journald.conf.d/99-sing-box.conf <<'EOF'
[Journal]
SystemMaxUse=200M
SystemMaxFileSize=50M
EOF

systemctl restart systemd-journald 2>/dev/null ||
    warn "journald 重启失败, 日志容量上限将在下次重启后生效"

# 生效用户与能力校验(drop-in 不再声明能力, 生效值来自官方单元默认集)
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

# 降权后 IPv4/IPv6 的 443 绑定全靠 CAP_NET_BIND_SERVICE, 绑不上就明确报出来
if ! ss -lntH "sport = :${VLESS_PORT}" | grep -q .; then
    journalctl -u sing-box -n 80 --no-pager
    die "sing-box 未监听 TCP ${VLESS_PORT}: 请依次查看 systemctl status sing-box, journalctl -u sing-box, ss -lntup, 确认端口与启动报错"
fi

if ! ss -lnuH "sport = :${HY2_PORT}" | grep -q .; then
    journalctl -u sing-box -n 80 --no-pager
    die "sing-box 未监听 UDP ${HY2_PORT} (Hysteria2): 请依次查看 systemctl status sing-box, journalctl -u sing-box, ss -lntup, 确认端口与启动报错"
fi

# 双栈部署时确认监听在 *:端口 (即 "::" 且 bindv6only=0), 否则 IPv4 一侧会连不上
if [[ "${HAS_IPV6}" == "true" ]]; then
    TCP_ADDRS="$(ss -lntH "sport = :${VLESS_PORT}" | awk '{print $4}' | tr '\n' ' ')"
    UDP_ADDRS="$(ss -lnuH "sport = :${HY2_PORT}" | awk '{print $4}' | tr '\n' ' ')"

    if [[ " ${TCP_ADDRS} " == *" *:${VLESS_PORT} "* && " ${UDP_ADDRS} " == *" *:${HY2_PORT} "* ]]; then
        echo "TCP ${VLESS_PORT} / UDP ${HY2_PORT} 均为双栈监听 (IPv4 + IPv6)"
    else
        warn "监听不是双栈 (预期 *:${VLESS_PORT}): TCP=${TCP_ADDRS:-无} UDP=${UDP_ADDRS:-无}; 请检查 net.ipv6.bindv6only 是否为 1"
    fi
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
echo "---- 服务状态 ----"
systemctl --no-pager --full status sing-box | head -n 12 || true
systemctl --no-pager --full status sing-box-hop | head -n 8 || true

echo
echo "---- 最近日志 ----"
journalctl -u sing-box -n 20 --no-pager || true

echo
echo "---- 防火墙放行清单 ----"
echo "TCP ${SSHD_PORT} (SSH)"
echo "TCP ${VLESS_PORT}"
echo "UDP ${HY2_PORT}"
echo "UDP ${HOP_START}-${HOP_END}"

detect_firewall

if [[ "${FW_MANAGED}" == "true" ]]; then
    echo "主机防火墙: nftables inet singbox_fw 已启用, 入站默认拒绝"
    echo "已放行: TCP ${SSHD_PORT} (SSH), TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
    if [[ -n "${SSHD_OTHER_PORTS:-}" ]]; then
        echo "提示: 另放行了 sshd 当前仍监听的${SSHD_OTHER_PORTS}, 把 sshd 改到 ${SSHD_PORT} 后重跑脚本即可收紧"
    fi
else
    case "${FW_STATE}" in
        drop)
            warn "检测到主机防火墙: ${FW_MSG}; 请手工确认已放行 TCP ${SSHD_PORT} (SSH), TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END}"
            if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
                echo "  ufw 参考: ufw allow ${SSHD_PORT}/tcp; ufw allow ${VLESS_PORT}/tcp; ufw allow ${HY2_PORT}/udp; ufw allow ${HOP_START}:${HOP_END}/udp"
            fi
            if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qx 'running'; then
                echo "  firewalld 参考: firewall-cmd --permanent --add-port=${SSHD_PORT}/tcp --add-port=${VLESS_PORT}/tcp --add-port=${HY2_PORT}/udp --add-port=${HOP_START}-${HOP_END}/udp && firewall-cmd --reload"
            fi
            ;;
        accept)
            echo "检测到 ${FW_MSG}; 未发现默认拒绝策略"
            ;;
        *)
            echo "未检测到 nft inet filter / inet singbox_fw / ufw / firewalld 防火墙, 端口默认放行"
            ;;
    esac
fi

echo
echo "---- Mihomo 节点 (可直接粘进 mihomo 配置的 proxies: 下) ----"
sed '1d' "${CLIENT_FILE}"

echo
echo "---- Mihomo 配置文件 ----"
echo "${CLIENT_FILE}"

if [[ "${HAS_IPV6}" == "true" ]]; then
    echo
    echo "IPv6 入口: ${PUBLIC_IPV6} (节点名带 -v6 后缀)"
    echo "提示: 域名目前只有 A 记录, 用域名连接仍只会走 IPv4; 要用域名走 IPv6 需先加 AAAA 记录, 否则请直接用上面的 IPv6 地址节点"
else
    echo
    echo "IPv6: 未检测到公网 IPv6, 本次只生成 IPv4 节点"
fi

echo
echo "=========================================="
echo "部署完成: 服务端就绪"
echo "客户端配置: cat ${CLIENT_FILE}"
if [[ "${HAS_IPV6}" == "true" ]]; then
    echo "公网入口: ${PUBLIC_IP} (IPv4) / ${PUBLIC_IPV6} (IPv6)"
else
    echo "公网入口: ${PUBLIC_IP} (IPv4, 无 IPv6)"
fi
echo "Hysteria2 服务端带宽: ${HY2_UP_MBPS}/${HY2_DOWN_MBPS} Mbps (按服务器实际带宽 ${HY2_BANDWIDTH} Mbps 的 80%)"
echo "Mihomo HY2 带宽: ${CLIENT_UP_MBPS}/${CLIENT_DOWN_MBPS} Mbps"
echo "Hysteria2 Hop: UDP ${HOP_START}-${HOP_END}, 间隔 ${HOP_INTERVAL} 秒"
echo "SSH 端口: ${SSHD_PORT} (重连: ssh -p ${SSHD_PORT} root@${PUBLIC_IP})"
if [[ "${HAS_IPV6}" == "true" ]]; then
    echo "SSH 连接 (IPv6): ssh -p ${SSHD_PORT} root@${PUBLIC_IPV6}"
fi
if [[ "${CLIENT_UPDATED}" == "true" ]]; then
    if [[ "${CRED_CHANGED}" == "true" ]]; then
        echo "连接参数有变化: 客户端需要更新配置 (cat ${CLIENT_FILE})"
    else
        echo "客户端配置已更新 (如入口 IP 变化), 请检查并与现有客户端配置对比: ${CLIENT_FILE}"
    fi
else
    echo "连接参数未变, 客户端无需修改"
fi
echo "=========================================="
echo "注意: 服务端就绪不代表客户端连接已经验证."

# ============================================================
# 16. 部署后巡检
# ============================================================

# 巡检阶段不因单项失败而中断, 逐项统计后统一给出结论与退出码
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

# 依赖命令先行检查: 巡检脚本不安装软件包, 缺依赖先提示再退出, 避免后续出现 command not found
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
    SOURCES_TEXT="$(apt_sources_text "${SOURCES_FILES[@]}")"

    if grep -qiE 'ubuntu\.com|jammy|noble' <<< "${SOURCES_TEXT}"; then
        fail "apt 源混有 Ubuntu 条目"
    elif grep -qiE 'bookworm' <<< "${SOURCES_TEXT}"; then
        fail "apt 源仍指向 bookworm"
    elif apt_sources_is_trixie "${SOURCES_TEXT}"; then
        ok "apt 源指向 Debian 13 (trixie / stable, 已检查 ${#SOURCES_FILES[@]} 个文件)"
    else
        fail "apt 源未指向 Debian 13 (trixie)"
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

    EXPECTED_LISTEN="0.0.0.0"
    if [[ "${HAS_IPV6}" == "true" ]]; then
        EXPECTED_LISTEN="::"
    fi

    LISTEN_HITS="$(grep -c "\"listen\": \"${EXPECTED_LISTEN}\"" "${CONFIG}" || true)"

    if [[ "${EXPECTED_LISTEN}" == "::" ]]; then
        if [[ "${LISTEN_HITS}" == "2" ]]; then
            ok "VLESS 与 Hysteria2 入站均监听 :: (IPv4 + IPv6 双栈)"
        else
            fail "入站监听不是双栈 ::, 匹配到 ${LISTEN_HITS}/2 个入站"
        fi
    else
        if [[ "${LISTEN_HITS}" == "2" ]]; then
            ok "VLESS 与 Hysteria2 入站均监听 0.0.0.0 (纯 IPv4)"
        else
            fail "入站监听不是 0.0.0.0, 匹配到 ${LISTEN_HITS}/2 个入站"
        fi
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

if [[ "${HAS_IPV6}" == "true" ]]; then
    TCP_ADDRS="$(ss -lntH "sport = :${VLESS_PORT}" | awk '{print $4}' | tr '\n' ' ')"
    UDP_ADDRS="$(ss -lnuH "sport = :${HY2_PORT}" | awk '{print $4}' | tr '\n' ' ')"

    [[ " ${TCP_ADDRS} " == *" *:${VLESS_PORT} "* ]] \
        && ok "TCP ${VLESS_PORT} 双栈监听 (IPv4 + IPv6)" \
        || fail "TCP ${VLESS_PORT} 未双栈监听 (当前: ${TCP_ADDRS:-无})"

    [[ " ${UDP_ADDRS} " == *" *:${HY2_PORT} "* ]] \
        && ok "UDP ${HY2_PORT} 双栈监听 (IPv4 + IPv6)" \
        || fail "UDP ${HY2_PORT} 未双栈监听 (当前: ${UDP_ADDRS:-无})"
fi

echo "-- TCP ${VLESS_PORT} --"
ss -lntp "sport = :${VLESS_PORT}"
echo "-- UDP ${HY2_PORT} --"
ss -lnup "sport = :${HY2_PORT}"
echo

# 4. Hysteria2 端口跳跃
echo "========== 4. Hysteria2 Hop =========="

if nft list table inet singbox_hy2hop >/dev/null 2>&1; then
    ok "nftables 跳跃表存在 (inet 表, 同时覆盖 IPv4 与 IPv6)"

    HOP_RULES="$(nft list table inet singbox_hy2hop)"

    if grep -Eq "iifname \"${IFACE}\" udp dport ${HOP_START}-${HOP_END} redirect to :${HY2_PORT}" <<< "${HOP_RULES}"; then
        ok "UDP ${HOP_START}-${HOP_END} 转发到 UDP ${HY2_PORT} (入接口 ${IFACE})"
    else
        fail "端口跳跃规则不符合预期 (预期 iifname \"${IFACE}\" udp dport ${HOP_START}-${HOP_END} redirect to :${HY2_PORT})"
    fi

    # 规则里一旦出现 ip saddr / ip daddr 这类 v4 地址匹配, 该规则只对 v4 生效
    if grep -Eq 'ip (saddr|daddr)' <<< "${HOP_RULES}"; then
        fail "端口跳跃规则含 IPv4 地址匹配 (ip saddr/daddr), IPv6 流量不会被转发"
    else
        ok "端口跳跃规则未写死 IPv4 地址匹配, IPv6 同样命中"
    fi

    printf '%s\n' "${HOP_RULES}"
else
    fail "nftables 跳跃表不存在"
fi
echo

# 5. 网络参数
echo "========== 5. 网络优化 =========="

CC=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo unknown)
QDISC=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo unknown)
RBUF=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
WBUF=$(sysctl -n net.core.wmem_max 2>/dev/null || echo 0)

[[ "${CC}" == "bbr" ]] \
    && ok "TCP 拥塞控制为 BBR" \
    || fail "TCP 拥塞控制异常: ${CC}"

[[ "${QDISC}" == "fq" ]] \
    && ok "默认队列算法为 FQ" \
    || fail "默认队列算法异常: ${QDISC}"

IFACE_QDISC_NOW="$(
    tc qdisc show dev "${IFACE}" 2>/dev/null |
    awk 'NR==1 {print $2}' || true
)"
[[ "${IFACE_QDISC_NOW}" == "fq" ]] \
    && ok "出口网卡 ${IFACE} 队列为 FQ" \
    || warn "出口网卡 ${IFACE} 队列为 ${IFACE_QDISC_NOW:-未知} (不是 fq)"

if systemctl is-enabled --quiet sing-box-fq >/dev/null 2>&1; then
    ok "sing-box-fq 已设置开机启动"
else
    warn "sing-box-fq 未设置开机启动, 重启后网卡 ${IFACE} 队列可能回到默认值"
fi

(( RBUF >= 16777216 )) \
    && ok "接收缓冲区符合预期" \
    || warn "rmem_max=${RBUF}"

(( WBUF >= 16777216 )) \
    && ok "发送缓冲区符合预期" \
    || warn "wmem_max=${WBUF}"

echo

# 6. 证书
echo "========== 6. Hysteria2 证书 =========="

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

# 7. 防火墙
echo "========== 7. 防火墙 =========="

# 同时识别 nft inet filter, ufw 与 firewalld, 任一在管都不报"默认放行"
detect_firewall

if ! command -v nft >/dev/null 2>&1; then
    fail "未安装 nftables"
elif [[ "${FW_MANAGED}" == "true" ]]; then
    ok "脚本管理的 nftables 防火墙已启用 (inet singbox_fw, 入站默认拒绝)"

    FW_RULES="$(nft list table inet singbox_fw 2>/dev/null || true)"
    for rule in \
        "tcp dport ${SSHD_PORT} accept" \
        "tcp dport ${VLESS_PORT} accept" \
        "udp dport ${HY2_PORT} accept" \
        "udp dport ${HOP_START}-${HOP_END} accept"; do
        if grep -qF "${rule}" <<< "${FW_RULES}"; then
            ok "防火墙已放行: ${rule}"
        else
            fail "防火墙缺少放行规则: ${rule}"
        fi
    done
    if [[ -n "${SSHD_OTHER_PORTS:-}" ]]; then
        warn "sshd 仍监听${SSHD_OTHER_PORTS}, 防火墙已临时一并放行; 请把 sshd 改到 ${SSHD_PORT} 后重跑脚本收紧"
    fi
elif [[ "${FW_STATE}" == "drop" ]]; then
    warn "检测到主机防火墙: ${FW_MSG}; 请确认 TCP ${SSHD_PORT} (SSH), TCP ${VLESS_PORT}, UDP ${HY2_PORT}, UDP ${HOP_START}-${HOP_END} 已放行"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi '^Status: active'; then
        echo "  ufw 参考: ufw allow ${SSHD_PORT}/tcp; ufw allow ${VLESS_PORT}/tcp; ufw allow ${HY2_PORT}/udp; ufw allow ${HOP_START}:${HOP_END}/udp"
        ufw status verbose 2>/dev/null | head -n 20
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state 2>/dev/null | grep -qx 'running'; then
        echo "  firewalld 参考: firewall-cmd --permanent --add-port=${SSHD_PORT}/tcp --add-port=${VLESS_PORT}/tcp --add-port=${HY2_PORT}/udp --add-port=${HOP_START}-${HOP_END}/udp && firewall-cmd --reload"
        firewall-cmd --list-all 2>/dev/null | head -n 20
    fi
elif [[ "${FW_STATE}" == "accept" ]]; then
    ok "检测到 ${FW_MSG}; 未启用默认拒绝策略"
else
    ok "未检测到 nft inet filter / inet singbox_fw / ufw / firewalld 防火墙 (端口默认放行)"
fi

# nftables.service 未启用时开机不会加载 /etc/nftables.conf, flush ruleset 也不会执行
if systemctl is-enabled --quiet nftables 2>/dev/null; then
    if [[ -f /etc/nftables.conf ]] &&
        grep -qE '^[[:space:]]*flush ruleset' /etc/nftables.conf; then
        warn "nftables.service 已启用且 /etc/nftables.conf 含 flush ruleset: 重启会清掉端口跳跃表, 需把跳跃规则并入 /etc/nftables.conf, 或重启后重载 sing-box-hop"
    elif [[ "${FW_MANAGED}" == "true" ]]; then
        ok "nftables.service 已启用且 /etc/nftables.conf 不含 flush ruleset, 重启不会清掉端口跳跃表"
    fi
else
    ok "nftables 未启用, 开机不加载 /etc/nftables.conf, 端口跳跃表由 sing-box-hop 重建, 重启不会丢失"
fi
echo

# 8. 客户端节点配置
echo "========== 8. 客户端节点配置 =========="

if [[ "${HAS_IPV6}" == "true" ]]; then
    EXPECT_NODES=6
else
    EXPECT_NODES=3
fi

if [[ -f "${CLIENT_FILE}" ]]; then
    ok "Mihomo 节点文件存在: ${CLIENT_FILE}"

    MIHOMO_PERM=$(stat -c '%a' "${CLIENT_FILE}")
    [[ "${MIHOMO_PERM}" == "600" ]] \
        && ok "Mihomo 节点文件权限为 600" \
        || warn "Mihomo 节点文件权限为 ${MIHOMO_PERM}, 建议 chmod 600 ${CLIENT_FILE}"

    NODE_LINES="$(grep -c '^[[:space:]]*- {name: ' "${CLIENT_FILE}" || true)"
    [[ "${NODE_LINES}" == "${EXPECT_NODES}" ]] \
        && ok "Mihomo 节点数量 ${NODE_LINES} (预期 ${EXPECT_NODES})" \
        || fail "Mihomo 节点数量 ${NODE_LINES}, 预期 ${EXPECT_NODES}"

    EXPECT_BW=$(( EXPECT_NODES / 3 * 2 ))
    BW_HITS="$(grep -cF "up: ${CLIENT_UP_MBPS}, down: ${CLIENT_DOWN_MBPS}" "${CLIENT_FILE}" || true)"
    [[ "${BW_HITS}" == "${EXPECT_BW}" ]] \
        && ok "Mihomo Hysteria2 带宽 up/down=${CLIENT_UP_MBPS}/${CLIENT_DOWN_MBPS} (${BW_HITS} 条)" \
        || fail "Mihomo Hysteria2 带宽与预期 ${CLIENT_UP_MBPS}/${CLIENT_DOWN_MBPS} 不一致 (匹配 ${BW_HITS}/${EXPECT_BW})"

    grep -qF "server: ${PUBLIC_IP}," "${CLIENT_FILE}" \
        && ok "Mihomo 含 IPv4 入口 ${PUBLIC_IP}" \
        || fail "Mihomo 缺少 IPv4 入口 ${PUBLIC_IP}"

    if [[ "${HAS_IPV6}" == "true" ]]; then
        grep -qF "server: \"${PUBLIC_IPV6}\"" "${CLIENT_FILE}" \
            && ok "Mihomo 含 IPv6 入口 ${PUBLIC_IPV6} (server 已加引号)" \
            || fail "Mihomo 缺少 IPv6 入口 ${PUBLIC_IPV6} 或 server 未加引号"

        if grep -qE "server: ${PUBLIC_IPV6}[,}]" "${CLIENT_FILE}"; then
            fail "Mihomo 中 IPv6 server 存在未加引号的写法"
        else
            ok "Mihomo 中 IPv6 server 均为引号写法"
        fi

        for suffix in vless hysteria2 hysteria2-hop; do
            grep -qF "name: '🇸🇬 ${suffix}-v6'" "${CLIENT_FILE}" \
                && ok "Mihomo 节点名含 -v6: ${suffix}" \
                || fail "Mihomo 缺少 -v6 节点: ${suffix}"
        done
    else
        echo "未检测到公网 IPv6, 本次只应有 IPv4 节点"
    fi
else
    fail "Mihomo 节点文件不存在: ${CLIENT_FILE}"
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

echo "SSH 重连命令: ssh -p ${SSHD_PORT} root@${PUBLIC_IP}"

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
