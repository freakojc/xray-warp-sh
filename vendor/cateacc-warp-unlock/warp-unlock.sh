#!/usr/bin/env bash
# ==============================================================================
# CatEacc Cloudflare WARP 免费解锁分流独立脚本（WireProxy SOCKS5 零失联方案）
# 仓库: https://github.com/CatEacc/vps-xray-runbook
# 特性:
#   - 采用 wireproxy 在本机 127.0.0.1:40000 暴露 WARP SOCKS5 出口，绝不修改宿主机路由表，零 SSH 失联风险
#   - 适用于机房 IP 跳 Google 验证码、解锁 ChatGPT / Netflix、或纯 IPv6 小鸡补 IPv4 出口
#   - 一键输出 Xray / sing-box 分流配置片段，并支持 systemd 自启与无痕卸载
# 用法:
#   bash warp-unlock.sh              交互菜单
#   bash warp-unlock.sh enable       非交互一键开启 WARP SOCKS5 (127.0.0.1:40000)
#   bash warp-unlock.sh status       查看状态与实时出口验证 (warp=on)
#   bash warp-unlock.sh uninstall    一键卸载并清理
# ==============================================================================
set -euo pipefail

WARP_DIR="/etc/cateacc-warp"
WP_BIN="/usr/local/bin/wireproxy"
WGCF_BIN="/usr/local/bin/wgcf"
SERVICE_FILE="/etc/systemd/system/cateacc-warp.service"
SOCKS_PORT="${WARP_PORT:-40000}"

if [ -t 1 ]; then
    R=$'\033[0m'; WHITE=$'\033[1;37m'; DIM=$'\033[2;37m'
    GREEN=$'\033[1;32m'; YELLOW=$'\033[1;33m'; CYAN=$'\033[1;36m'
    SKY=$'\033[0;96m'; RED=$'\033[1;31m'; ORANGE=$'\033[0;33m'
else
    R=""; WHITE=""; DIM=""; GREEN=""; YELLOW=""; CYAN=""; SKY=""; RED=""; ORANGE=""
fi

require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        printf "  ${RED}[错误]${R} 请使用 root 权限运行本脚本（如 sudo bash warp-unlock.sh）\n" >&2
        exit 1
    fi
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) printf "  ${RED}[错误]${R} 暂不支持架构: %s\n" "$(uname -m)" >&2; exit 1 ;;
    esac
}

install_bins() {
    local arch
    arch=$(detect_arch)
    mkdir -p /tmp/cateacc-warp-dl "$WARP_DIR"

    if [ ! -x "$WP_BIN" ]; then
        printf "  ${SKY}-> 正在下载官方 wireproxy (%s)...${R}\n" "$arch"
        local wp_tag
        wp_tag=$(curl -fsSm 10 https://api.github.com/repos/whyvl/wireproxy/releases/latest | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | cut -d'"' -f4 || echo "v1.0.9")
        curl -fsSL -o /tmp/cateacc-warp-dl/wp.tar.gz "https://github.com/whyvl/wireproxy/releases/download/${wp_tag}/wireproxy_linux_${arch}.tar.gz"
        tar -xzf /tmp/cateacc-warp-dl/wp.tar.gz -C /tmp/cateacc-warp-dl
        install -m 755 /tmp/cateacc-warp-dl/wireproxy "${WP_BIN}.new" && mv -f "${WP_BIN}.new" "$WP_BIN"
    fi

    if [ ! -x "$WGCF_BIN" ]; then
        printf "  ${SKY}-> 正在下载官方 wgcf (%s)...${R}\n" "$arch"
        local wgcf_tag
        wgcf_tag=$(curl -fsSm 10 https://api.github.com/repos/ViRb3/wgcf/releases/latest | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | cut -d'"' -f4 || echo "v2.2.22")
        local wgcf_ver="${wgcf_tag#v}"
        curl -fsSL -o "${WGCF_BIN}.new" "https://github.com/ViRb3/wgcf/releases/download/${wgcf_tag}/wgcf_${wgcf_ver}_linux_${arch}"
        chmod 755 "${WGCF_BIN}.new" && mv -f "${WGCF_BIN}.new" "$WGCF_BIN"
    fi

    rm -rf /tmp/cateacc-warp-dl
}

enable_warp() {
    require_root
    install_bins
    mkdir -p "$WARP_DIR"
    cd "$WARP_DIR"

    if [ ! -f "${WARP_DIR}/wgcf-profile.conf" ]; then
        printf "  ${SKY}-> 正在向 Cloudflare 免费注册 WARP WireGuard 账号...${R}\n"
        "$WGCF_BIN" register --accept-tos >/dev/null
        "$WGCF_BIN" generate >/dev/null
    fi

    # 转换为 wireproxy 配置，仅监听 127.0.0.1:${SOCKS_PORT}，绝不触碰宿主机路由表
    python3 - << PY
import re
from pathlib import Path

src = Path("${WARP_DIR}/wgcf-profile.conf").read_text(encoding="utf-8")
priv = re.search(r"PrivateKey\s*=\s*(\S+)", src).group(1)
addrs = [a.strip() for a in re.findall(r"Address\s*=\s*([^\n]+)", src)]
pub = re.search(r"PublicKey\s*=\s*(\S+)", src).group(1)
ep = re.search(r"Endpoint\s*=\s*(\S+)", src).group(1)
# 若默认域名解析异常，保留官方 engage.cloudflareclient.com:2408
lines = [
    "[Interface]",
    f"PrivateKey = {priv}",
]
for a in addrs:
    for item in a.split(","):
        item = item.strip()
        if item:
            lines.append(f"Address = {item}")
lines += [
    "DNS = 1.1.1.1",
    "MTU = 1280",
    "",
    "[Peer]",
    f"PublicKey = {pub}",
    f"Endpoint = {ep}",
    "AllowedIPs = 0.0.0.0/0",
    "AllowedIPs = ::/0",
    "KeepAlive = 25",
    "",
    "[Socks5]",
    "BindAddress = 127.0.0.1:${SOCKS_PORT}",
]
out = Path("${WARP_DIR}/wireproxy.conf")
out.write_text("\n".join(lines) + "\n", encoding="utf-8")
out.chmod(0o600)
PY

    cat > "$SERVICE_FILE" << EOF
[Unit]
Description=CatEacc Cloudflare WARP WireProxy SOCKS5
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${WP_BIN} -c ${WARP_DIR}/wireproxy.conf
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now cateacc-warp.service
    sleep 2

    show_status
    echo ""
    printf "  ${CYAN}【Xray / 3x-ui 出站配置参考（按需分流 AI / 流媒体走 WARP）】${R}\n"
    cat << EOF
  {
    "tag": "warp-out",
    "protocol": "socks",
    "settings": { "servers": [{ "address": "127.0.0.1", "port": ${SOCKS_PORT} }] }
  }
EOF
    printf "  ${CYAN}【sing-box 出站配置参考】${R}\n"
    cat << EOF
  { "type": "socks", "tag": "warp-out", "server": "127.0.0.1", "server_port": ${SOCKS_PORT} }
EOF
}

show_status() {
    echo ""
    printf "  ${CYAN}CatEacc${R} ${DIM}· Cloudflare WARP WireProxy SOCKS5 状态${R}\n"
    echo "=================================================================="
    if systemctl is-active --quiet cateacc-warp.service 2>/dev/null; then
        printf "  服务状态 : ${GREEN}运行中 (127.0.0.1:%s)${R}\n" "$SOCKS_PORT"
        local trace warp_st warp_ip
        trace=$(curl -fsSm 8 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)
        warp_st=$(printf '%s\n' "$trace" | awk -F= '$1=="warp"{print $2}')
        warp_ip=$(printf '%s\n' "$trace" | awk -F= '$1=="ip"{print $2}')
        if [ "$warp_st" = "on" ] || [ "$warp_st" = "plus" ]; then
            printf "  WARP 验证: ${GREEN}warp=%s${R}  |  出口 IP: ${WHITE}%s${R}\n" "$warp_st" "${warp_ip:-unknown}"
        else
            printf "  WARP 验证: ${YELLOW}暂未检测到 warp=on，请稍候几秒再查 status${R}\n"
        fi
    else
        printf "  服务状态 : ${YELLOW}未运行${R}\n"
    fi
    echo "=================================================================="
}

uninstall_warp() {
    require_root
    systemctl disable --now cateacc-warp.service 2>/dev/null || true
    rm -f "$SERVICE_FILE"
    rm -rf "$WARP_DIR"
    systemctl daemon-reload 2>/dev/null || true
    printf "  ${GREEN}[完成]${R} 已卸载 WARP WireProxy 服务并清理配置。\n"
}

main() {
    local cmd="${1:-}"
    case "$cmd" in
        enable|install|1) enable_warp; exit 0 ;;
        status|check|2)   show_status; exit 0 ;;
        uninstall|remove|3) uninstall_warp; exit 0 ;;
        -h|--help)
            echo "用法: bash warp-unlock.sh [enable | status | uninstall]  (可通过 WARP_PORT=40000 自定义本地端口)"
            exit 0 ;;
        "") ;;
        *) printf "  ${RED}[错误]${R} 未知参数: %s\n" "$cmd" >&2; exit 1 ;;
    esac

    echo ""
    printf "  ${CYAN}CatEacc${R} ${DIM}· Cloudflare WARP 免费解锁分流（WireProxy 零失联版）${R}\n"
    echo "=================================================================="
    printf "  ${GREEN}[1]${R} ${WHITE}一键开启 WARP SOCKS5 (127.0.0.1:%s)${R} ${DIM}· 解锁 AI/流媒体/纯 v6 补 v4${R}\n" "$SOCKS_PORT"
    printf "  ${GREEN}[2]${R} ${WHITE}查看 WARP 运行状态与出口验证${R} ${DIM}· 只读${R}\n"
    printf "  ${GREEN}[3]${R} ${WHITE}一键卸载并清理${R}\n"
    echo ""
    local pick=""
    read -rp "  请选择操作 [1-3] (回车默认 1): " pick || pick="1"
    case "${pick:-1}" in
        1) enable_warp ;;
        2) show_status ;;
        3) uninstall_warp ;;
        *) printf "  ${RED}[错误]${R} 无效选项: %s\n" "$pick"; exit 1 ;;
    esac
}

main "$@"
