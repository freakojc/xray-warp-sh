#!/usr/bin/env bash
# =============================================================================
# xray-warp-sh — 给 233boy/Xray 增加 Cloudflare WARP 解锁分流的独立选项
# SPDX-License-Identifier: GPL-3.0-only
#
# 来源与许可（详见 NOTICE 与 LICENSE / LICENSE.MIT）:
#   - 适配对象: 233boy/Xray (https://github.com/233boy/Xray, GPL-3.0)
#     本脚本按 233boy 的目录布局与配置结构工作；integrate 子命令会向其管理脚本
#     注入一个 WARP 菜单项，注入代码随本项目按 GPL-3.0 分发。
#   - WARP 安装部分: 改编自 CatEacc/vps-xray-runbook 的 warp-unlock.sh
#     (https://github.com/CatEacc/vps-xray-runbook, MIT, Copyright (c) 2026 CatEacc)
#     MIT 原文见 LICENSE.MIT；该部分并入本项目后整体按 GPL-3.0 分发，亦可单独按 MIT 使用。
#   - 其余部分（Xray 分流补丁、IPv4 解析策略、WS 心跳、菜单集成、CLI）为本项目原创，
#     按 GPL-3.0 分发。
#
# 调测结论（写进了默认行为）:
#   1) wireproxy v1.1.x 的 ResolveStrategy=auto 在双栈 WARP 下优先走 IPv6，
#      会让 Gemini 会话同时出现 WARP v4/v6 两个出口 IP，触发 Google
#      "异常流量 IP A ≠ IP B"。本脚本默认写入 [Resolve] ResolveStrategy = ipv4。
#   2) 233boy 的 outbounds/routing 全在 /etc/xray/config.json，三个入站共用；
#      /etc/xray/conf/*.json 只并入 inbounds。规则插在 api 规则之后、geoip:cn
#      等规则之前，且不改变 outbounds 顺序（direct 必须保持第一个 = 默认出口）。
#   3) geosite:google-gemini 依赖较新的 geosite.dat；缺失时 Xray 直接报
#      "illegal domain rule"，脚本会自动降级为显式域名列表。
#   4) 经 Cloudflare 橙云的 WS 入站建议加 wsSettings.heartbeatPeriod（默认 30s），
#      规避 CF 对空闲 WebSocket 约 100s 的断连。
#   5) 客户端侧连接 Cloudflare 的优选 IP 也会影响 Gemini：某个 CF 入口 IP 不通时
#      换一个 CF IP 即可（属于客户端设置，与 Xray 服务端分流无关）。
# =============================================================================
set -uo pipefail

SCRIPT_VERSION="1.3.1"

# ---------- 可覆盖的默认值 ----------
WARP_DIR="${WARP_DIR:-/etc/cateacc-warp}"                 # 与上游 warp-unlock.sh 一致，便于接管旧安装
WP_BIN="${WP_BIN:-/usr/local/bin/wireproxy}"
WGCF_BIN="${WGCF_BIN:-/usr/local/bin/wgcf}"
WARP_SERVICE="${WARP_SERVICE:-cateacc-warp}"
WARP_SERVICE_FILE="${WARP_SERVICE_FILE:-/etc/systemd/system/${WARP_SERVICE}.service}"
SOCKS_PORT="${WARP_PORT:-40000}"
WARP_TAG="${WARP_TAG:-warp-out}"
WARP_PROFILE_FILE="${WARP_PROFILE_FILE:-/etc/xray-warp-sh/profile}"
WARP_UNLOCK_PROFILE="${WARP_UNLOCK_PROFILE:-}"
WARP_RESOLVE_STRATEGY="${WARP_RESOLVE_STRATEGY:-ipv4}"    # ipv4 | ipv6 | auto
WARP_FORCE_V4ONLY="${WARP_FORCE_V4ONLY:-0}"               # 1 = 连隧道地址也去掉 IPv6
WARP_WS_HEARTBEAT="${WARP_WS_HEARTBEAT:-30}"              # WS 入站 heartbeatPeriod（秒）

XRAY_CONF="${XRAY_CONF:-/etc/xray/config.json}"
XRAY_CONF_DIR="${XRAY_CONF_DIR:-/etc/xray/conf}"
XRAY_BIN="${XRAY_BIN:-}"
XRAY_SH_DIR="${XRAY_SH_DIR:-/etc/xray/sh}"
XRAY_MGR_BIN="${XRAY_MGR_BIN:-/usr/local/bin/xray}"
XRAY_WARP_BIN="${XRAY_WARP_BIN:-/usr/local/bin/xray-warp}"
XRAY_WARP_VENDOR_DIR="${XRAY_WARP_VENDOR_DIR:-/usr/local/share/xray-warp-sh/vendor/233boy-xray}"
XRAY_WARP_CATEACC_DIR="${XRAY_WARP_CATEACC_DIR:-/usr/local/share/xray-warp-sh/vendor/cateacc-warp-unlock}"
XRAY_WARP_REPO_DIR="${XRAY_WARP_REPO_DIR:-}"
WARP_PROFILE_REQ="${WARP_UNLOCK_PROFILE:-}"
CATEACC_DIR=""
VENDOR_DIR=""
SELF_SRC="${BASH_SOURCE[0]:-$0}"
SELF_DIR="$(cd "$(dirname "$SELF_SRC")" 2>/dev/null && pwd)" || SELF_DIR=""

DO_RESTART=1
DO_XRAY_PATCH=1
DO_GUARD=1
PURGE=0
ASSUME_YES=0
QUIET=0
FORCE_REWRITE=0
GUARD_PATH_UNIT="${GUARD_PATH_UNIT:-/etc/systemd/system/xray-warp-guard.path}"
GUARD_SVC_UNIT="${GUARD_SVC_UNIT:-/etc/systemd/system/xray-warp-guard.service}"

# ---------- 输出 ----------
if [ -t 1 ]; then
    C_R=$'\033[0m'; C_G=$'\033[1;32m'; C_Y=$'\033[1;33m'; C_RD=$'\033[1;31m'; C_C=$'\033[1;36m'
else
    C_R=""; C_G=""; C_Y=""; C_RD=""; C_C=""
fi
log()  { printf ' %s\n' "$*"; }
ok()   { printf ' %s[OK]%s %s\n' "$C_G" "$C_R" "$*"; }
warn() { printf ' %s[!]%s %s\n' "$C_Y" "$C_R" "$*"; }
err()  { printf ' %s[错误]%s %s\n' "$C_RD" "$C_R" "$*" >&2; }
die()  { err "$*"; exit 1; }

need_root() {
    if [ "$(id -u)" -ne 0 ] && [ "${ALLOW_NON_ROOT:-0}" != "1" ]; then
        die "请用 root 运行（sudo $0 $*）"
    fi
}
need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "缺少命令: $1"
}

svc_active() { systemctl is-active --quiet "$WARP_SERVICE" 2>/dev/null; }

trace_get() {
    curl -fsSm 10 -x "socks5h://127.0.0.1:${SOCKS_PORT}" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null
}
trace_field() { # $1=trace text, $2=key
    printf '%s\n' "$1" | awk -F= -v k="$2" '$1 == k { print $2; exit }'
}

# =============================================================================
# 第一部分：WARP 安装 / 状态 / 卸载
# 改编自 CatEacc/vps-xray-runbook 的 warp-unlock.sh（MIT, Copyright (c) 2026 CatEacc）
# 改动：wireproxy 配置增加 [Resolve] ResolveStrategy（修复双栈出口导致 Gemini IP≠IP），
#       旧版 wireproxy 自动升级、启动等待与出口校验、策略切换命令。
# =============================================================================

detect_arch() {
    case "$(uname -m)" in
        x86_64 | amd64)  echo "amd64" ;;
        aarch64 | arm64) echo "arm64" ;;
        *) return 1 ;;
    esac
}

github_latest_tag() { # $1 = repo api url
    curl -fsSL --connect-timeout 8 --max-time 20 "$1" 2>/dev/null \
        | grep -oE '"tag_name"[[:space:]]*:[[:space:]]*"[^"]+"' | head -n 1 | cut -d'"' -f4
}

# 新版 windtf/wireproxy (>= v1.1.2) 才支持 [Resolve] ResolveStrategy；旧版二进制里没有这个字符串
wireproxy_supports_resolve() {
    [ -x "$WP_BIN" ] && grep -aq 'ResolveStrategy' "$WP_BIN" 2>/dev/null
}

install_wireproxy() {
    need_cmd curl
    need_cmd tar
    local arch tag tmp
    arch=$(detect_arch) || die "不支持的 CPU 架构: $(uname -m)"
    tag=$(github_latest_tag "https://api.github.com/repos/whyvl/wireproxy/releases/latest" || true)
    tag="${tag:-v1.1.3}"
    tmp=$(mktemp -d) || die "mktemp 失败"
    log "下载 wireproxy ${tag} (${arch}) ..."
    if ! curl -fsSL --connect-timeout 10 --max-time 180 -o "$tmp/wp.tar.gz" \
        "https://github.com/whyvl/wireproxy/releases/download/${tag}/wireproxy_linux_${arch}.tar.gz"; then
        rm -rf "$tmp"
        die "wireproxy 下载失败，请检查服务器到 GitHub 的网络"
    fi
    tar -xzf "$tmp/wp.tar.gz" -C "$tmp" 2>/dev/null || { rm -rf "$tmp"; die "wireproxy 解压失败"; }
    [ -s "$tmp/wireproxy" ] || { rm -rf "$tmp"; die "wireproxy 压缩包里没有 wireproxy 可执行文件"; }
    install -m 755 "$tmp/wireproxy" "${WP_BIN}.new" && mv -f "${WP_BIN}.new" "$WP_BIN" || { rm -rf "$tmp"; die "安装 wireproxy 失败"; }
    rm -rf "$tmp"
    wireproxy_supports_resolve || die "安装的 wireproxy 不支持 ResolveStrategy，请检查下载源"
    ok "wireproxy 已安装: $WP_BIN"
}

install_wgcf() {
    need_cmd curl
    local arch tag ver
    arch=$(detect_arch) || die "不支持的 CPU 架构: $(uname -m)"
    tag=$(github_latest_tag "https://api.github.com/repos/ViRb3/wgcf/releases/latest" || true)
    tag="${tag:-v2.2.22}"
    ver="${tag#v}"
    log "下载 wgcf ${tag} (${arch}) ..."
    if ! curl -fsSL --connect-timeout 10 --max-time 180 -o "${WGCF_BIN}.new" \
        "https://github.com/ViRb3/wgcf/releases/download/${tag}/wgcf_${ver}_linux_${arch}"; then
        rm -f "${WGCF_BIN}.new"
        die "wgcf 下载失败"
    fi
    chmod 755 "${WGCF_BIN}.new" && mv -f "${WGCF_BIN}.new" "$WGCF_BIN" || die "安装 wgcf 失败"
    ok "wgcf 已安装: $WGCF_BIN"
}

ensure_warp_bins() {
    if ! wireproxy_supports_resolve; then
        if [ -x "$WP_BIN" ]; then
            warn "现有 wireproxy 不支持 ResolveStrategy，升级到最新版..."
        fi
        install_wireproxy
    fi
    [ -x "$WGCF_BIN" ] || install_wgcf
}

ensure_warp_profile() {
    if [ ! -s "${WARP_DIR}/wgcf-profile.conf" ]; then
        mkdir -p "$WARP_DIR" && chmod 700 "$WARP_DIR"
        log "向 Cloudflare 注册免费 WARP 账号 (wgcf register / generate)..."
        ( cd "$WARP_DIR" && "$WGCF_BIN" register --accept-tos >/dev/null && "$WGCF_BIN" generate >/dev/null ) \
            || die "wgcf 注册失败，请稍后重试"
    fi
    [ -s "${WARP_DIR}/wgcf-profile.conf" ] || die "缺少 ${WARP_DIR}/wgcf-profile.conf"
}

# 由 wgcf-profile.conf 生成 wireproxy.conf（只在初始化/重新生成时调用；切换策略不会覆盖手工修改）
gen_wireproxy_conf() {
    local profile="${WARP_DIR}/wgcf-profile.conf" out="${WARP_DIR}/wireproxy.conf"
    local priv pub endpoint strategy
    local -a raw=() v4=() v6=()
    local a

    priv=$(sed -n 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*//p' "$profile" | head -n 1 | tr -d '\r' | sed 's/[[:space:]]*$//')
    pub=$(sed -n 's/^[[:space:]]*PublicKey[[:space:]]*=[[:space:]]*//p' "$profile" | head -n 1 | tr -d '\r' | sed 's/[[:space:]]*$//')
    endpoint=$(sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*//p' "$profile" | head -n 1 | tr -d '\r' | sed 's/[[:space:]]*$//')
    [ -n "$priv" ] && [ -n "$pub" ] && [ -n "$endpoint" ] || die "解析 ${profile} 失败（PrivateKey/PublicKey/Endpoint）"

    mapfile -t raw < <(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$profile" | tr ',' '\n' | tr -d ' \r' | sed '/^$/d')
    for a in "${raw[@]}"; do
        if [[ "$a" == *:* ]]; then v6+=("$a"); else v4+=("$a"); fi
    done
    [ "${#v4[@]}" -gt 0 ] || die "wgcf-profile.conf 中没有 IPv4 Address"

    strategy="$WARP_RESOLVE_STRATEGY"
    case "$strategy" in ipv4 | ipv6 | auto) ;; *) die "WARP_RESOLVE_STRATEGY 只能是 ipv4 | ipv6 | auto" ;; esac

    {
        echo "# 由 xray-warp-sh 生成（源: ${profile}）"
        echo "[Interface]"
        echo "PrivateKey = ${priv}"
        for a in "${v4[@]}"; do echo "Address = ${a}"; done
        if [ "$WARP_FORCE_V4ONLY" != "1" ]; then
            for a in "${v6[@]}"; do echo "Address = ${a}"; done
        fi
        echo "DNS = 1.1.1.1"
        echo "MTU = 1280"
        echo
        echo "[Peer]"
        echo "PublicKey = ${pub}"
        echo "Endpoint = ${endpoint}"
        echo "AllowedIPs = 0.0.0.0/0"
        if [ "$WARP_FORCE_V4ONLY" != "1" ]; then echo "AllowedIPs = ::/0"; fi
        echo "KeepAlive = 25"
        echo
        echo "[Socks5]"
        echo "BindAddress = 127.0.0.1:${SOCKS_PORT}"
        echo
        echo "[Resolve]"
        echo "ResolveStrategy = ${strategy}"
    } > "$out" || die "写入 ${out} 失败"
    chmod 600 "$out"
}

write_warp_service() {
    mkdir -p "$(dirname "$WARP_SERVICE_FILE")"
    cat > "$WARP_SERVICE_FILE" <<EOF
[Unit]
Description=Cloudflare WARP WireProxy SOCKS5 (xray-warp-sh)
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
}

wait_warp_port() { # 最多等约 20 秒
    local i
    for i in $(seq 1 40); do
        if (exec 3<>"/dev/tcp/127.0.0.1/${SOCKS_PORT}") 2>/dev/null; then
            exec 3>&- 2>/dev/null || true
            return 0
        fi
        sleep 0.5
    done
    return 1
}

wait_warp_trace() { # 最多等约 20 秒拿到 warp=on/plus 的 trace，结果放全局 WARP_TRACE
    local i t w
    WARP_TRACE=""
    for i in $(seq 1 20); do
        t=$(trace_get || true)
        w=$(trace_field "$t" warp)
        if [ "$w" = "on" ] || [ "$w" = "plus" ]; then WARP_TRACE="$t"; return 0; fi
        sleep 1
    done
    return 1
}

print_warp_summary() {
    local t="${WARP_TRACE:-}" ip loc wp strategy
    strategy=$(sed -n 's/^[[:space:]]*ResolveStrategy[[:space:]]*=[[:space:]]*//p' "${WARP_DIR}/wireproxy.conf" 2>/dev/null | head -n 1)
    ip=$(trace_field "$t" ip); loc=$(trace_field "$t" loc); wp=$(trace_field "$t" warp)
    log "WARP 服务   : $(svc_active && echo '运行中' || echo '未运行') (127.0.0.1:${SOCKS_PORT})"
    log "解析策略    : ${strategy:-未设置}   ([Resolve] ResolveStrategy)"
    if [ -n "$ip" ]; then
        log "WARP 出口   : ip=${ip}  loc=${loc:-?}  warp=${wp:-?}"
        if [[ "$ip" == *:* ]]; then
            warn "当前 WARP 出口是 IPv6。Google 可能误判地区，且与 IPv4 混用会触发 Gemini「异常流量 IP A ≠ IP B」"
            warn "建议执行: sudo xray-warp strategy ipv4"
        elif [ "$strategy" != "ipv4" ]; then
            warn "出口当前为 IPv4，但解析策略是 ${strategy:-空}；如仍出现 IP≠IP 请执行: sudo xray-warp strategy ipv4"
        else
            ok "WARP 出口为单一 IPv4（Gemini 不再看到 IPv6/IPv4 两个来源 IP）"
        fi
    else
        warn "无法经 WARP 获取 cdn-cgi/trace：请检查 systemctl status ${WARP_SERVICE} / journalctl -u ${WARP_SERVICE}"
    fi
}

# 安装或修复 WARP 服务（不碰 Xray）
warp_install_core() {
    need_root
    need_cmd systemctl
    ensure_warp_bins
    ensure_warp_profile
    gen_wireproxy_conf
    write_warp_service
    systemctl enable "$WARP_SERVICE" >/dev/null 2>&1 || true
    log "启动 ${WARP_SERVICE} ..."
    systemctl restart "$WARP_SERVICE" || die "systemctl restart ${WARP_SERVICE} 失败"
    if ! wait_warp_port; then
        systemctl status "$WARP_SERVICE" --no-pager -l 2>/dev/null | tail -n 12 >&2 || true
        die "WARP 服务没有监听 127.0.0.1:${SOCKS_PORT}。查看日志: journalctl -u ${WARP_SERVICE} -n 50 --no-pager"
    fi
    if ! wait_warp_trace; then
        warn "端口已监听，但 20 秒内未从 WARP 拿到 warp=on 的 trace；仍继续，稍后用 xray-warp status 复查"
    fi
    ok "WARP 已就绪: SOCKS5 127.0.0.1:${SOCKS_PORT}（仅本机监听）"
    print_warp_summary
}

# 切换解析策略（ipv4 / ipv6 / auto）并重启 WARP
cmd_strategy() {
    local strategy="${1:-}"
    need_root
    need_cmd systemctl
    case "$strategy" in ipv4 | ipv6 | auto) ;; *) die "用法: xray-warp strategy <ipv4|ipv6|auto>" ;; esac
    local conf="${WARP_DIR}/wireproxy.conf"
    [ -f "$conf" ] || die "未找到 $conf，请先运行: xray-warp install"
    if ! wireproxy_supports_resolve; then
        warn "现有 wireproxy 不支持 ResolveStrategy，升级到最新版..."
        install_wireproxy || die "wireproxy 升级失败"
    fi
    cp -a "$conf" "${conf}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
    local tmp; tmp=$(mktemp) || die "mktemp 失败"
    awk -v s="$strategy" '
        BEGIN { inres = 0; done = 0 }
        /^\[/ {
            if (inres && !done) { print "ResolveStrategy = " s; done = 1 }
            inres = ($0 ~ /^\[Resolve\][[:space:]]*$/)
        }
        inres && /^[[:space:]]*ResolveStrategy[[:space:]]*=/ { print "ResolveStrategy = " s; done = 1; next }
        { print }
        END { if (inres && !done) print "ResolveStrategy = " s }
    ' "$conf" > "$tmp" || { rm -f "$tmp"; die "生成新配置失败"; }
    if ! grep -q '^\[Resolve\]' "$tmp"; then
        printf '\n[Resolve]\nResolveStrategy = %s\n' "$strategy" >> "$tmp"
    fi
    cat "$tmp" > "$conf"; rm -f "$tmp"
    systemctl restart "$WARP_SERVICE" || die "systemctl restart ${WARP_SERVICE} 失败"
    wait_warp_port || die "WARP 重启后未监听 127.0.0.1:${SOCKS_PORT}，请查看 journalctl -u ${WARP_SERVICE} -n 50 --no-pager"
    WARP_TRACE=""
    wait_warp_trace || true
    ok "已设置 ResolveStrategy = ${strategy} 并重启 WARP"
    print_warp_summary
}

# 卸载 WARP 服务（不碰 Xray）
cmd_warp_uninstall() {
    need_root
    if systemctl list-unit-files 2>/dev/null | grep -q "^${WARP_SERVICE}.service"; then
        systemctl disable --now "$WARP_SERVICE" 2>/dev/null || true
    fi
    rm -f "$WARP_SERVICE_FILE"
    systemctl daemon-reload 2>/dev/null || true
    rm -rf "$WARP_DIR"
    if [ "$PURGE" = 1 ]; then
        rm -f "$WP_BIN" "$WGCF_BIN"
        ok "已卸载 WARP 服务、配置与二进制"
    else
        ok "已卸载 WARP 服务并清理 ${WARP_DIR}（保留二进制，--purge 可一并删除）"
    fi
}

# =============================================================================
# 第二部分：Xray 分流补丁（本项目原创，针对 233boy/Xray 的配置结构适配）
#   /etc/xray/config.json        -> log/dns/api/policy/routing/inbounds(api)/outbounds
#   /etc/xray/conf/*.json        -> 每个文件仅含一个 inbound（-confdir 合并）
#   /etc/xray/bin/xray           -> Xray core（/usr/local/bin/xray 是 233boy 管理脚本，不能用它做 -test）
# =============================================================================

# ---------------------------------------------------------------------------
# 分流域名清单（按类别分组；profile 决定哪些类别经 WARP 出站）
#   gemini    : Google 全生态 + Gemini / AI Studio / Gemini API（最小改动）
#   ai        : gemini + OpenAI/ChatGPT + Anthropic/Claude（默认）
#   streaming : Netflix + Disney+ + Spotify（WARP 是共享出口，流媒体不保证可用，需自测）
#   all       : 以上全部
# 档位来源: WARP_UNLOCK_PROFILE 环境变量 > ${WARP_PROFILE_FILE} > 默认 ai
# ---------------------------------------------------------------------------
EXPLICIT_GOOGLE=(
    "domain:gemini.google.com"
    "domain:gemini.google"
    "domain:generativelanguage.googleapis.com"
    "domain:aistudio.google.com"
    "domain:ai.studio"
    "domain:makersuite.google.com"
    "domain:bard.google.com"
    "domain:deepmind.google"
    "domain:deepmind.com"
    "domain:labs.google"
    "domain:jules.google.com"
    "domain:notebooklm.google.com"
    "domain:notebooklm-pa.googleapis.com"
    "domain:ai.google.dev"
    "domain:proactivebackend-pa.googleapis.com"
    "domain:robinfrontend-pa.googleapis.com"
    "domain:geminiweb-pa.clients.google.com"
    "domain:geminiweb-pa.clients6.google.com"
    "domain:alkalimakersuite-pa.clients.google.com"
    "domain:alkalimakersuite-pa.clients6.google.com"
    "domain:alkalicore-pa.clients6.google.com"
    "domain:webchannel-alkalimakersuite-pa.clients6.google.com"
    "domain:appsgenaiserver-pa.clients.google.com"
    "domain:appsgenaiserver-pa.clients6.google.com"
    "domain:appsgenaiserver-pa.googleapis.com"
    "domain:cloudaicompanion.googleapis.com"
    "domain:cloudcode-pa.googleapis.com"
    "domain:daily-cloudcode-pa.googleapis.com"
    "domain:aisandbox-pa.googleapis.com"
    "domain:gemini.gstatic.com"
    "domain:google.com"
    "domain:gstatic.com"
    "domain:googleapis.com"
    "domain:googleusercontent.com"
)
EXPLICIT_OPENAI=(
    "domain:openai.com"
    "domain:chatgpt.com"
    "domain:oaistatic.com"
    "domain:oaiusercontent.com"
    "domain:openai.org"
)
EXPLICIT_ANTHROPIC=(
    "domain:anthropic.com"
    "domain:claude.ai"
    "domain:claude.com"
    "domain:clau.de"
)
EXPLICIT_NETFLIX=(
    "domain:netflix.com"
    "domain:netflix.net"
    "domain:nflxvideo.net"
    "domain:nflximg.net"
    "domain:nflximg.com"
    "domain:nflxext.com"
    "domain:nflxso.net"
)
EXPLICIT_DISNEY=(
    "domain:disneyplus.com"
    "domain:disney-plus.net"
    "domain:disneystreaming.com"
    "domain:dssott.com"
    "domain:bamgrid.com"
    "domain:disney.com"
)
EXPLICIT_SPOTIFY=(
    "domain:spotify.com"
    "domain:scdn.co"
    "domain:spotifycdn.com"
    "domain:spotifycdn.net"
    "domain:pscdn.co"
    "domain:spoti.fi"
)

# 当前档位：环境变量 > 配置文件 > gemini
xray_profile_value() {
    local p="${WARP_UNLOCK_PROFILE:-}"
    if [ -z "$p" ] && [ -f "$WARP_PROFILE_FILE" ]; then
        p=$(head -n 1 "$WARP_PROFILE_FILE" 2>/dev/null | tr -d '[:space:]')
    fi
    [ -n "$p" ] || p="ai"
    printf '%s' "$p"
}

# 档位 -> 类别列表（空格分隔）
xray_profile_cats() {
    case "$1" in
        gemini) echo "google" ;;
        ai) echo "google openai anthropic" ;;
        streaming) echo "netflix disney spotify" ;;
        all) echo "google openai anthropic netflix disney spotify" ;;
        *) return 1 ;;
    esac
}

xray_profile_desc() {
    case "$1" in
        gemini) echo "Google 全生态 + Gemini/AI Studio/API（最小改动）" ;;
        ai) echo "Gemini/Google + OpenAI/ChatGPT + Anthropic/Claude（默认）" ;;
        streaming) echo "Netflix + Disney+ + Spotify（WARP 共享出口，流媒体不保证可用）" ;;
        all) echo "以上全部（Google/Gemini + OpenAI + Anthropic + Netflix + Disney+ + Spotify）" ;;
        *) echo "未知档位" ;;
    esac
}

# 生成域名列表 JSON。level: 0=全部 geosite 分类；1=去掉 geosite:google-gemini；2=不用任何 geosite（仅显式域名）
xray_domains_json() {
    local level="${1:-0}" profile="${2:-$(xray_profile_value)}" cats cat
    local -a all=()
    cats=$(xray_profile_cats "$profile") || { profile="ai"; cats="google openai anthropic"; }
    for cat in $cats; do
        case "$cat" in
            google)
                if [ "$level" -eq 0 ]; then all+=("geosite:google-gemini"); fi
                if [ "$level" -le 1 ]; then all+=("geosite:google"); fi
                all+=("${EXPLICIT_GOOGLE[@]}")
                ;;
            openai)
                if [ "$level" -le 1 ]; then all+=("geosite:openai"); fi
                all+=("${EXPLICIT_OPENAI[@]}")
                ;;
            anthropic)
                if [ "$level" -le 1 ]; then all+=("geosite:anthropic"); fi
                all+=("${EXPLICIT_ANTHROPIC[@]}")
                ;;
            netflix)
                if [ "$level" -le 1 ]; then all+=("geosite:netflix"); fi
                all+=("${EXPLICIT_NETFLIX[@]}")
                ;;
            disney)
                if [ "$level" -le 1 ]; then all+=("geosite:disney"); fi
                all+=("${EXPLICIT_DISNEY[@]}")
                ;;
            spotify)
                if [ "$level" -le 1 ]; then all+=("geosite:spotify"); fi
                all+=("${EXPLICIT_SPOTIFY[@]}")
                ;;
        esac
    done
    jq -cn --args '$ARGS.positional' "${all[@]}"
}

# 仅写入档位文件（不触发补丁），失败即退出
profile_write() {
    local name="$1"
    case "$name" in gemini | ai | streaming | all) ;; *) die "未知档位: $name（可选 gemini | ai | streaming | all）" ;; esac
    need_root
    mkdir -p "$(dirname "$WARP_PROFILE_FILE")" 2>/dev/null || die "无法创建 $(dirname "$WARP_PROFILE_FILE")"
    printf '%s\n' "$name" > "$WARP_PROFILE_FILE" || die "写入 ${WARP_PROFILE_FILE} 失败"
}

# 交互式选择要经 WARP 解锁的服务
profile_choose() { # $1 = skip_patch(非空表示只写档位、由 repair 负责应用)
    local defer="${1:-}" c name=""
    if [ ! -t 0 ] && [ "${WARP_PROFILE_ALLOW_NONINTERACTIVE:-0}" != "1" ]; then
        warn "非交互环境，请用: sudo xray-warp profile set <gemini|ai|streaming|all>"
        return 1
    fi
    echo
    printf ' %s选择要经 Cloudflare WARP 解锁分流的服务%s\n' "$C_C" "$C_R"
    echo "  1) 仅 Gemini / Google（最小改动）"
    echo "  2) AI 全家桶：Gemini + ChatGPT/OpenAI + Claude/Anthropic（默认）"
    echo "  3) 流媒体：Netflix + Disney+ + Spotify"
    echo "  4) 两者都要：AI 全家桶 + 流媒体"
    echo "  0) 取消（保持当前档位）"
    read -rp " 请选择 [回车默认 2 = AI 全家桶]: " c || c=""
    case "${c:-2}" in
        1) name="gemini" ;;
        2) name="ai" ;;
        3) name="streaming" ;;
        4) name="all" ;;
        0 | "") log "已取消，档位保持 $(xray_profile_value)"; return 0 ;;
        gemini | ai | streaming | all) name="$c" ;;
        *) warn "无效选项: $c"; return 1 ;;
    esac
    profile_write "$name"
    ok "分流档位: ${name} —— $(xray_profile_desc "$name")"
    if [ -n "$defer" ]; then return 0; fi
    if [ -f "$XRAY_CONF" ]; then cmd_xray_patch; else warn "未找到 $XRAY_CONF，装好后执行 sudo xray-warp patch"; fi
}

cmd_profile() {
    local act="${1:-show}" arg="${2:-}" apply=1
    if [ "$arg" = "--no-apply" ]; then apply=0; arg=""; fi
    case "$act" in
        show | status)
            log "当前分流档位: $(xray_profile_value) —— $(xray_profile_desc "$(xray_profile_value)")"
            log "配置文件: ${WARP_PROFILE_FILE}（环境变量 WARP_UNLOCK_PROFILE 可临时覆盖）"
            log "可选档位:"
            log "  gemini    $(xray_profile_desc gemini)"
            log "  ai        $(xray_profile_desc ai)"
            log "  streaming $(xray_profile_desc streaming)"
            log "  all       $(xray_profile_desc all)"
            log "交互选择: sudo xray-warp profile choose   直接指定: sudo xray-warp profile set <档位>"
            ;;
        choose | ask)
            if [ "$arg" = "gemini" ] || [ "$arg" = "ai" ] || [ "$arg" = "streaming" ] || [ "$arg" = "all" ]; then
                profile_write "$arg"
                ok "分流档位: ${arg} —— $(xray_profile_desc "$arg")"
                if [ "$apply" = 1 ] && [ -f "$XRAY_CONF" ]; then cmd_xray_patch; fi
            else
                profile_choose "$( [ "$apply" = 0 ] && echo defer )"
            fi
            ;;
        set)
            case "$arg" in gemini | ai | streaming | all) ;; *) die "用法: xray-warp profile set <gemini|ai|streaming|all>" ;; esac
            profile_write "$arg"
            ok "已保存分流档位: ${arg}（$(xray_profile_desc "$arg")）"
            if [ "$apply" = 1 ] && [ -f "$XRAY_CONF" ]; then cmd_xray_patch; fi
            ;;
        *) die "用法: xray-warp profile [show | choose | set <gemini|ai|streaming|all>]" ;;
    esac
}

detect_xray_bin() {
    if [ -n "$XRAY_BIN" ] && [ -x "$XRAY_BIN" ]; then return 0; fi
    local cand
    for cand in /etc/xray/bin/xray /usr/local/x-ui/bin/xray-linux-amd64 /usr/local/x-ui/bin/xray-linux-arm64-v8a; do
        if [ -x "$cand" ]; then XRAY_BIN="$cand"; return 0; fi
    done
    if command -v systemctl >/dev/null 2>&1; then
        cand=$(systemctl cat xray.service 2>/dev/null | sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' | head -n 1)
        if [ -n "$cand" ] && [ -x "$cand" ]; then XRAY_BIN="$cand"; return 0; fi
    fi
    return 1
}

# 给 jq 输入原配置 + --argjson domains，输出打好补丁的完整配置
xray_patch_jq() {
    jq --arg warp "$WARP_TAG" --argjson port "$SOCKS_PORT" --argjson domains "$1" '
      (.outbounds // []) as $obs
      | ($obs | map(select(.protocol == "blackhole")) | .[0] | if . == null then null else .tag end) as $bh
      | (($obs | map(select(.tag != $warp))) + [{
            tag: $warp,
            protocol: "socks",
            settings: { servers: [{ address: "127.0.0.1", port: $port }] }
          }]) as $newobs
      | (.routing // {}) as $routing
      | (($routing.rules // []) | map(select((
            (.outboundTag == $warp)
            or ($bh != null and .outboundTag == $bh and .network == "udp"
                and ((.port | tostring) == "443")
                and (((.domain // []) | index("domain:gemini.google.com")) != null))
          ) | not))) as $kept
      | ([ (if $bh != null then
              { type: "field", domain: $domains, network: "udp", port: "443", outboundTag: $bh }
            else empty end),
           { type: "field", domain: $domains, outboundTag: $warp } ]) as $new
      | ($kept | to_entries | map(select(
            (.value.inboundTag == ["api"]) or (.value.outboundTag == "api")
          )) | .[0] | if . == null then -1 else .key end) as $api
      | .outbounds = $newobs
      | .routing = ($routing | .rules = ($kept[0:($api + 1)] + $new + $kept[($api + 1):]))
    ' "$XRAY_CONF"
}

xray_summary() {
    log "outbounds: $(jq -r '[.outbounds[].tag] | join(", ")' "$XRAY_CONF" 2>/dev/null || echo '?')"
    jq -r '
      "routing rules:",
      (.routing.rules | to_entries[] |
        "  [\(.key)] -> \(.value.outboundTag // "-")  network=\(.value.network // "-")  " +
        (((.value.domain // .value.ip // .value.inboundTag // .value.protocol // ["*"])[0:2]) | join(", ")))
    ' "$XRAY_CONF" 2>/dev/null || true
}

restart_xray_checked() {
    if command -v systemctl >/dev/null 2>&1 && systemctl cat xray.service >/dev/null 2>&1; then
        systemctl restart xray || return 1
        sleep 1
        systemctl is-active --quiet xray || return 1
        ok "xray 已重启"
        return 0
    fi
    warn "未检测到 systemd 的 xray.service，请手动重启 Xray 使新配置生效"
    return 0
}

# 语义比较两个 JSON 文件是否等价（忽略格式/空白）
# 说明：不用进程替换 + diff，避免某些环境（MSYS/并发）下子进程输出未落盘造成偶发误判
json_same() {
    [ -f "$1" ] && [ -f "$2" ] || return 1
    local a b
    a=$(jq -S -c . "$1" 2>/dev/null) || return 1
    b=$(jq -S -c . "$2" 2>/dev/null) || return 1
    [ "$a" = "$b" ]
}

# 生成打好补丁的配置到 $1（必须是 .json 结尾的路径），按 geosite 可用性自动选级别。
# 成功返回 0 且 PATCH_LEVEL=0/1/2；失败返回 1 且 XRAY_TEST_ERR 为最后一次 xray -test 输出。
xray_build_patched() {
    local outfile="$1"
    local level domains out
    PATCH_LEVEL=""
    XRAY_TEST_ERR=""
    for level in 0 1 2; do
        domains=$(xray_domains_json "$level" "$(xray_profile_value)") || return 1
        if ! xray_patch_jq "$domains" > "$outfile" 2>/dev/null; then
            XRAY_TEST_ERR="jq 处理配置失败（请检查 $XRAY_CONF 是否为合法 JSON）"
            return 1
        fi
        if out=$("$XRAY_BIN" run -test -config "$outfile" -confdir "$XRAY_CONF_DIR" 2>&1); then
            PATCH_LEVEL="$level"
            return 0
        fi
        XRAY_TEST_ERR="$out"
        if printf '%s' "$out" | grep -qE 'illegal domain rule|geosite'; then
            if [ "$level" -lt 2 ]; then
                [ "$QUIET" = 1 ] || warn "当前 geosite.dat 不可用该 geosite 分类（level ${level}），自动降级规则重试..."
                continue
            fi
        fi
        return 1
    done
    return 1
}

# 应用 Xray 补丁：生成 ->（geosite 自动降级）-> xray -test -> 与现有配置比较（相同则跳过）-> 备份写入 -> 重启（可回滚）
cmd_xray_patch() {
    need_root
    need_cmd jq
    [ -f "$XRAY_CONF" ] || die "找不到主配置 $XRAY_CONF（本工具适配 233boy/Xray 的默认布局；其他路径可用 XRAY_CONF=... 指定）"
    detect_xray_bin || die "没找到 Xray core 二进制（/etc/xray/bin/xray）。可用 XRAY_BIN=/path/to/xray 指定"
    [ -d "$XRAY_CONF_DIR" ] || warn "confdir $XRAY_CONF_DIR 不存在，仅用主配置校验"

    # Xray 按扩展名识别配置格式：临时文件必须以 .json 结尾
    local tmpdir tmp
    tmpdir=$(mktemp -d) || die "mktemp 失败"
    tmp="${tmpdir}/config.json"
    if ! xray_build_patched "$tmp"; then
        err "Xray 配置校验未通过，未改动原配置"
        [ -n "${XRAY_TEST_ERR:-}" ] && printf '%s\n' "$XRAY_TEST_ERR" | tail -n 6 >&2
        rm -rf "$tmpdir"
        exit 1
    fi
    local level="$PATCH_LEVEL"

    if [ "$FORCE_REWRITE" != 1 ] && json_same "$XRAY_CONF" "$tmp"; then
        rm -rf "$tmpdir"
        ok "Xray 分流补丁已是最新（规则级别 ${level}），无需改动"
        return 0
    fi

    local bak="${XRAY_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
    if [ -e "$bak" ]; then bak="${bak}.$$"; fi
    cp -a "$XRAY_CONF" "$bak" || { rm -rf "$tmpdir"; die "备份失败"; }
    cat "$tmp" > "$XRAY_CONF"; rm -rf "$tmpdir"      # 保留原文件权限与 inode
    if [ "$level" -ge 2 ]; then
        warn "当前 geosite.dat 缺少所需分类，已降级为仅显式域名。可执行 xray update dat 更新 geosite 后重跑本命令"
    elif [ "$level" -eq 1 ]; then
        warn "geosite:google-gemini 不可用，已降级为其余 geosite 分类 + 显式域名"
    fi
    ok "已写入 $XRAY_CONF（备份: $bak；规则级别: ${level}）"
    xray_summary

    if [ "$DO_RESTART" = 1 ]; then
        if ! restart_xray_checked; then
            err "xray 重启后未处于 active，回滚配置并重启..."
            cp -a "$bak" "$XRAY_CONF"
            systemctl restart xray 2>/dev/null || true
            exit 1
        fi
    else
        log "已指定 --no-restart，稍后手动执行: systemctl restart xray"
    fi
    log "验证: 浏览器无痕窗口访问 Gemini；或看访问日志 [入站tag >> ${WARP_TAG}]"
}

# 撤销 Xray 补丁（只移除本工具添加的出站与规则）
cmd_xray_unpatch() {
    need_root
    need_cmd jq
    [ -f "$XRAY_CONF" ] || die "找不到主配置 $XRAY_CONF"
    detect_xray_bin || die "没找到 Xray core 二进制（可用 XRAY_BIN=/path/to/xray 指定）"
    local bak="${XRAY_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
    if [ -e "$bak" ]; then bak="${bak}.$$"; fi
    cp -a "$XRAY_CONF" "$bak" || die "备份失败"
    local tmpdir tmp
    tmpdir=$(mktemp -d) || die "mktemp 失败"
    tmp="${tmpdir}/config.json"
    jq --arg warp "$WARP_TAG" '
      .outbounds = ((.outbounds // []) | map(select(.tag != $warp)))
      | .routing.rules = ((.routing.rules // []) | map(select(
          (.outboundTag != $warp)
          and ( ((.network // "") != "udp")
                or (((.port // "") | tostring) != "443")
                or (((.domain // []) | index("domain:gemini.google.com")) == null) )
        )))
    ' "$XRAY_CONF" > "$tmp" || { rm -rf "$tmpdir"; die "jq 处理失败"; }
    if ! "$XRAY_BIN" run -test -config "$tmp" -confdir "$XRAY_CONF_DIR" >/dev/null 2>&1; then
        rm -rf "$tmpdir"; die "撤销后的配置未通过校验，未做改动（备份: $bak）"
    fi
    cat "$tmp" > "$XRAY_CONF"; rm -rf "$tmpdir"
    ok "已移除 ${WARP_TAG} 出站与相关规则（备份: $bak）"
    if [ "$DO_RESTART" = 1 ]; then
        if ! restart_xray_checked; then
            err "xray 重启失败，回滚配置..."
            cp -a "$bak" "$XRAY_CONF"; systemctl restart xray 2>/dev/null || true; exit 1
        fi
    fi
}

# 把 WS 心跳/嗅探写入入站文件（不校验不重启）。
# $1=秒数 $2=备份/临时目录。
# 返回 0=有文件被修改；1=无变化；2=处理失败（已修改的文件由调用方用 ws_restore 恢复）
ws_apply() {
    local secs="$1" bdir="$2" f base newf changed=0 ws_n
    WS_CHANGED=0
    mkdir -p "$bdir" || return 2
    for f in "$XRAY_CONF_DIR"/*.json; do
        [ -f "$f" ] || continue
        # 只处理含 WS 入站的文件，避免重排无关文件
        ws_n=$(jq '[(.inbounds // [])[] | select((.streamSettings.network // "") == "ws")] | length' "$f" 2>/dev/null || echo 0)
        [ "${ws_n:-0}" -gt 0 ] || continue
        base=$(basename "$f")
        newf="${bdir}/${base}"
        if ! jq --argjson hb "$secs" '
              .inbounds |= map(
                if ((.streamSettings.network // "") == "ws") then
                  .streamSettings.wsSettings = ((.streamSettings.wsSettings // {}) + {heartbeatPeriod: $hb})
                  | .sniffing = ((.sniffing // {}) + {enabled: true, destOverride: ((((.sniffing // {}).destOverride // ["http", "tls"]) + ["quic"]) | unique)})
                else . end)
            ' "$f" > "$newf" 2>/dev/null; then
            return 2
        fi
        # 语义比较：已经满足（心跳存在、嗅探含 quic）则不动文件，避免触发守护循环
        if json_same "$f" "$newf"; then continue; fi
        cp -a "$f" "${bdir}/${base}.orig" || return 2
        cp -a "$f" "${f}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
        if ! cat "$newf" > "$f"; then return 2; fi
        changed=1
        [ "$QUIET" = 1 ] || log "已更新: $f（已备份为 .bak.时间戳）"
    done
    WS_CHANGED="$changed"
    if [ "$changed" = 1 ]; then return 0; fi
    return 1
}

ws_restore() { # $1=ws_apply 使用的目录
    local f base
    [ -d "$1" ] || return 0
    for f in "$XRAY_CONF_DIR"/*.json; do
        base=$(basename "$f")
        if [ -f "$1/${base}.orig" ]; then cat "$1/${base}.orig" > "$f"; fi
    done
}

# 只读检查：是否还有 WS 入站缺 heartbeatPeriod 或嗅探缺 quic（不改文件）。
# 返回 0=需要修复；1=已满足；2=没有 WS 入站
ws_needs_fix() {
    local f base tmpf ws_n need=0 total=0
    local td; td=$(mktemp -d) || return 2
    for f in "$XRAY_CONF_DIR"/*.json; do
        [ -f "$f" ] || continue
        ws_n=$(jq '[(.inbounds // [])[] | select((.streamSettings.network // "") == "ws")] | length' "$f" 2>/dev/null || echo 0)
        [ "${ws_n:-0}" -gt 0 ] || continue
        total=$((total + 1))
        base=$(basename "$f")
        tmpf="${td}/${base}"
        jq --argjson hb "$WARP_WS_HEARTBEAT" '
              .inbounds |= map(
                if ((.streamSettings.network // "") == "ws") then
                  .streamSettings.wsSettings = ((.streamSettings.wsSettings // {}) + {heartbeatPeriod: $hb})
                  | .sniffing = ((.sniffing // {}) + {enabled: true, destOverride: ((((.sniffing // {}).destOverride // ["http", "tls"]) + ["quic"]) | unique)})
                else . end)
            ' "$f" > "$tmpf" 2>/dev/null || { rm -rf "$td"; return 2; }
        if ! json_same "$f" "$tmpf"; then need=1; break; fi
    done
    rm -rf "$td"
    if [ "$total" = 0 ]; then return 2; fi
    if [ "$need" = 1 ]; then return 0; fi
    return 1
}

# 给经 Cloudflare 橙云的 WS 入站加 WebSocket 心跳（默认 30s），并补齐嗅探 quic
cmd_ws_heartbeat() {
    local secs="${1:-$WARP_WS_HEARTBEAT}"
    need_root
    need_cmd jq
    [[ "$secs" =~ ^[0-9]+$ ]] && [ "$secs" -ge 1 ] || die "用法: xray-warp ws-heartbeat [秒数，默认 ${WARP_WS_HEARTBEAT}]"
    detect_xray_bin || die "没找到 Xray core 二进制（可用 XRAY_BIN=/path/to/xray 指定）"
    [ -d "$XRAY_CONF_DIR" ] || die "找不到 $XRAY_CONF_DIR"
    local tmpdir; tmpdir=$(mktemp -d) || die "mktemp 失败"
    local rc=0
    ws_apply "$secs" "$tmpdir" || rc=$?
    if [ "$rc" = 2 ]; then
        ws_restore "$tmpdir"; rm -rf "$tmpdir"
        die "处理 $XRAY_CONF_DIR 下的入站配置失败，已恢复"
    fi
    if [ "$rc" = 1 ]; then
        rm -rf "$tmpdir"; ok "没有需要修改的 WS 入站（已含心跳/嗅探或没有 WS 入站）"; return 0
    fi
    if ! "$XRAY_BIN" run -test -config "$XRAY_CONF" -confdir "$XRAY_CONF_DIR" >/dev/null 2>&1; then
        ws_restore "$tmpdir"; rm -rf "$tmpdir"
        die "修改后配置校验失败，已恢复原入站配置"
    fi
    rm -rf "$tmpdir"
    ok "已为 WS 入站设置 heartbeatPeriod=${secs}s 并补齐嗅探 quic"
    if command -v systemctl >/dev/null 2>&1 && systemctl cat xray.service >/dev/null 2>&1; then
        systemctl restart xray && sleep 1 && systemctl is-active --quiet xray && ok "xray 已重启" || warn "xray 重启异常，请执行 systemctl status xray"
    else
        warn "未检测到 systemd 的 xray.service，请手动重启 Xray"
    fi
}

# =============================================================================
# 第三部分：233boy 管理脚本菜单接入（本项目原创，GPL-3.0）
#   在 /etc/xray/sh/src/core.sh 注入 __xray_warp_cli 钩子、mainmenu 第 11 项、
#   is_main_menu 的 11) 分支、main() 的 warp|w 分派；在 help.sh 增加帮助行。
#   幂等；改动前备份；bash -n 校验失败自动放弃。233boy 更新脚本后需重新执行。
# =============================================================================
_warp_integrate_py() {
    need_cmd python3
    XRAY_SH_DIR="$XRAY_SH_DIR" python3 - "$1" <<'PY'
import os
import re
import shutil
import subprocess
import sys
import time

mode = sys.argv[1] if len(sys.argv) > 1 else "integrate"
sh_dir = os.environ.get("XRAY_SH_DIR", "/etc/xray/sh")
core = os.path.join(sh_dir, "src", "core.sh")
helpf = os.path.join(sh_dir, "src", "help.sh")

MARK_B = "# >>> xray-warp-sh hook >>>"
MARK_E = "# <<< xray-warp-sh hook <<<"
MENU_TEXT = "WARP 解锁分流 (xray-warp-sh)"
HELP_TEXT = "   warp [...]                                      管理 WARP 解锁分流 (xray-warp-sh)"
HOOK = "\n".join([
    MARK_B,
    "# 由 xray-warp-sh 注入：WARP 解锁分流入口（可用 xray-warp unintegrate 撤销）",
    "__xray_warp_cli() {",
    "    if [[ -x /usr/local/bin/xray-warp ]]; then",
    '        /usr/local/bin/xray-warp "$@"',
    "    else",
    '        msg "未找到 /usr/local/bin/xray-warp，请先安装 xray-warp-sh"',
    "    fi",
    "}",
    MARK_E,
    "",
    "",
])
MENU_ITEM = '    "' + MENU_TEXT + '"\n'
CASE_ANCHOR = "    10)\n        load help.sh\n        about\n        ;;\n    esac\n}\n"
CASE_NEW = "    10)\n        load help.sh\n        about\n        ;;\n    11)\n        __xray_warp_cli\n        ;;\n    esac\n}\n"
DISPATCH_ANCHOR = "    xapi)\n        api ${@:2}\n        ;;\n"
DISPATCH_NEW = DISPATCH_ANCHOR + "    warp | w)\n        __xray_warp_cli ${@:2}\n        ;;\n"
CASE_BLOCK = "    11)\n        __xray_warp_cli\n        ;;\n"
DISPATCH_BLOCK = "    warp | w)\n        __xray_warp_cli ${@:2}\n        ;;\n"
HELP_ANCHOR = '            "其他:"\n'
HELP_LINE = '            "' + HELP_TEXT + '"\n'


def read(p):
    with open(p, encoding="utf-8") as f:
        return f.read()


def bash_ok(path):
    r = subprocess.run(["bash", "-n", path], capture_output=True, text=True)
    return r.returncode == 0, r.stderr.strip()


def backup(path):
    b = path + ".bak.xray-warp." + time.strftime("%Y%m%d-%H%M%S")
    if os.path.exists(b):
        b += "." + str(os.getpid())
    shutil.copy2(path, b)
    return b


def write_checked(path, text):
    tmp = path + ".xray-warp.tmp"
    with open(tmp, "w", encoding="utf-8", newline="") as f:
        f.write(text)
    okv, msg = bash_ok(tmp)
    if not okv:
        os.unlink(tmp)
        return False, msg
    shutil.copymode(path, tmp)
    os.replace(tmp, path)
    return True, ""


if not os.path.isfile(core):
    print("找不到 233boy 管理脚本: " + core)
    sys.exit(1)

s = read(core)
changed = False
notes = []

if mode == "integrate":
    if MARK_B not in s:
        idx = s.find("is_main_menu() {")
        if idx < 0:
            print("锚点未找到: is_main_menu()（233boy 脚本版本可能不同），未做任何修改")
            sys.exit(2)
        s = s[:idx] + HOOK + s[idx:]
        changed = True
        notes.append("已注入 __xray_warp_cli 钩子")
    if MENU_TEXT not in s:
        i = s.find("mainmenu=(")
        j = s.find('"关于"\n)', i) if i >= 0 else -1
        if i < 0 or j < 0:
            print("锚点未找到: mainmenu 数组（233boy 脚本版本可能不同），未做任何修改")
            sys.exit(2)
        k = j + len('"关于"\n')
        s = s[:k] + MENU_ITEM + s[k:]
        changed = True
        notes.append('已追加主菜单项: "' + MENU_TEXT + '"')
    if "__xray_warp_cli\n        ;;" not in s:
        if CASE_ANCHOR not in s:
            print("锚点未找到: is_main_menu 的 10) 分支（233boy 脚本版本可能不同），未做任何修改")
            sys.exit(2)
        s = s.replace(CASE_ANCHOR, CASE_NEW, 1)
        changed = True
        notes.append("已添加菜单分支 11)")
    if "warp | w)" not in s:
        if DISPATCH_ANCHOR not in s:
            print("锚点未找到: main() 的 xapi 分支（233boy 脚本版本可能不同），未做任何修改")
            sys.exit(2)
        s = s.replace(DISPATCH_ANCHOR, DISPATCH_NEW, 1)
        changed = True
        notes.append("已添加命令分派: warp | w")
elif mode == "unintegrate":
    if MARK_B in s:
        s2 = re.sub(re.escape(MARK_B) + r".*?" + re.escape(MARK_E) + r"\n\n?", "", s, count=1, flags=re.S)
        if s2 != s:
            s = s2
            changed = True
            notes.append("已移除 __xray_warp_cli 钩子")
    if MENU_ITEM in s:
        s = s.replace(MENU_ITEM, "", 1)
        changed = True
        notes.append("已移除主菜单项")
    if CASE_BLOCK in s:
        s = s.replace(CASE_BLOCK, "", 1)
        changed = True
        notes.append("已移除菜单分支 11)")
    if DISPATCH_BLOCK in s:
        s = s.replace(DISPATCH_BLOCK, "", 1)
        changed = True
        notes.append("已移除命令分派: warp | w")
else:
    print("未知模式: " + mode)
    sys.exit(2)

if changed:
    bak = backup(core)
    okv, msg = write_checked(core, s)
    if not okv:
        print("bash -n 校验失败，原文件未改动: " + msg)
        sys.exit(3)
    print("core.sh 已更新（备份: " + bak + "）")
    for n in notes:
        print("  - " + n)
else:
    if mode == "integrate":
        print("core.sh 已是接入状态，无需改动")
    else:
        print("core.sh 没有 xray-warp-sh 的注入内容，无需改动")

if os.path.isfile(helpf):
    h = read(helpf)
    h0 = h
    if mode == "integrate":
        if HELP_TEXT not in h and HELP_ANCHOR in h:
            h = h.replace(HELP_ANCHOR, HELP_LINE + HELP_ANCHOR, 1)
    else:
        h = h.replace(HELP_LINE, "")
    if h != h0:
        bak = backup(helpf)
        okv, msg = write_checked(helpf, h)
        if okv:
            print("help.sh 已更新（备份: " + bak + "）")
        else:
            print("help.sh 校验失败，已跳过: " + msg)
PY
}

cmd_integrate() { need_root; _warp_integrate_py integrate; }
cmd_unintegrate() { need_root; _warp_integrate_py unintegrate; }

# =============================================================================
# 第三部分之二：自动修复 / 自动守护 / 升级 233boy 脚本（v1.1.0 新增）
#   233boy 的 `xray fix / change / ...` 会用模板重写入站文件（丢失 heartbeatPeriod、
#   destOverride 的 quic）；`xray fix-config.json` 会重写 config.json（丢失 warp-out）；
#   `xray update sh` 会覆盖 /etc/xray/sh（丢失菜单 hook）。这些操作都不会动服务端核心/证书。
#   repair 幂等地把上述适配补回来；guard 用 systemd path 单元在文件变化后自动执行 repair。
# =============================================================================

# 确保 wireproxy.conf 的解析策略为 $1；返回 0=有改动，1=无变化，2=失败
strategy_ensure() {
    local strategy="$1" conf="${WARP_DIR}/wireproxy.conf" cur tmp
    case "$strategy" in ipv4 | ipv6 | auto) ;; *) return 2 ;; esac
    [ -f "$conf" ] || return 1
    cur=$(sed -n 's/^[[:space:]]*ResolveStrategy[[:space:]]*=[[:space:]]*//p' "$conf" | head -n 1 | tr -d '[:space:]')
    if [ "$cur" = "$strategy" ]; then return 1; fi
    tmp=$(mktemp) || return 2
    awk -v s="$strategy" '
        BEGIN { inres = 0; done = 0 }
        /^\[/ {
            if (inres && !done) { print "ResolveStrategy = " s; done = 1 }
            inres = ($0 ~ /^\[Resolve\][[:space:]]*$/)
        }
        inres && /^[[:space:]]*ResolveStrategy[[:space:]]*=/ { print "ResolveStrategy = " s; done = 1; next }
        { print }
        END { if (inres && !done) print "ResolveStrategy = " s }
    ' "$conf" > "$tmp" || { rm -f "$tmp"; return 2; }
    if ! grep -q '^\[Resolve\]' "$tmp"; then
        printf '\n[Resolve]\nResolveStrategy = %s\n' "$strategy" >> "$tmp"
    fi
    cp -a "$conf" "${conf}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
    if ! cat "$tmp" > "$conf"; then rm -f "$tmp"; return 2; fi
    rm -f "$tmp"
    return 0
}

guard_render() { # $1=输出 path 文件 $2=输出 service 文件
    local -a paths=()
    local f p
    [ -f "$XRAY_CONF" ] && paths+=("$XRAY_CONF")
    [ -d "$XRAY_CONF_DIR" ] && paths+=("$XRAY_CONF_DIR")
    if [ -d "$XRAY_CONF_DIR" ]; then
        for f in "$XRAY_CONF_DIR"/*.json; do [ -f "$f" ] && paths+=("$f"); done
    fi
    [ -d "$XRAY_SH_DIR/src" ] && paths+=("$XRAY_SH_DIR/src")
    [ -f "$WARP_DIR/wireproxy.conf" ] && paths+=("$WARP_DIR/wireproxy.conf")
    [ -f "$WARP_DIR/wgcf-profile.conf" ] && paths+=("$WARP_DIR/wgcf-profile.conf")
    {
        echo "# 由 xray-warp-sh 生成；${XRAY_CONF_DIR} 下新增的入站文件由目录变更触发 repair 后再自动纳入监视"
        echo "[Unit]"
        echo "Description=xray-warp-sh guard: watch 233boy Xray files and re-apply WARP/WS/menu adaptations"
        echo
        echo "[Path]"
        for p in "${paths[@]}"; do echo "PathModified=$p"; done
        echo "Unit=xray-warp-guard.service"
        echo
        echo "[Install]"
        echo "WantedBy=multi-user.target"
    } > "$1"
    cat > "$2" <<EOF
[Unit]
Description=xray-warp-sh guard: repair WARP/Xray adaptations after 233boy updates
After=network.target

[Service]
Type=oneshot
ExecStart=$XRAY_WARP_BIN repair --quiet
TimeoutStartSec=180
Nice=10
EOF
}

# 幂等写入/刷新守护单元；返回 0=有改动，1=无改动，2=失败
guard_sync_units() {
    local td rc=1
    td=$(mktemp -d) || return 2
    guard_render "$td/path" "$td/svc" || { rm -rf "$td"; return 2; }
    if ! cmp -s "$td/path" "$GUARD_PATH_UNIT" 2>/dev/null || ! cmp -s "$td/svc" "$GUARD_SVC_UNIT" 2>/dev/null; then
        if cp "$td/path" "$GUARD_PATH_UNIT" && cp "$td/svc" "$GUARD_SVC_UNIT"; then rc=0; fi
    fi
    rm -rf "$td"
    return "$rc"
}

cmd_guard() {
    local act="${1:-status}"
    case "$act" in
        enable)
            need_root
            need_cmd systemctl
            [ -f "$XRAY_CONF" ] || die "找不到 $XRAY_CONF，尚未安装 233boy/Xray"
            [ -x "$XRAY_WARP_BIN" ] || warn "未找到 $XRAY_WARP_BIN；守护服务会执行它，请先用 install.sh 安装"
            guard_sync_units
            systemctl daemon-reload || die "systemctl daemon-reload 失败"
            systemctl enable xray-warp-guard.path >/dev/null 2>&1 || true
            systemctl restart xray-warp-guard.path || die "启用 xray-warp-guard.path 失败"
            sleep 1
            if systemctl is-active --quiet xray-warp-guard.path; then
                ok "自动守护已开启：${XRAY_CONF}、${XRAY_CONF_DIR}/*.json、${XRAY_SH_DIR}/src、${WARP_DIR}/wireproxy.conf 变化后自动执行 xray-warp repair"
            else
                warn "xray-warp-guard.path 未处于 active，请查看: systemctl status xray-warp-guard.path --no-pager"
            fi
            ;;
        disable)
            need_root
            systemctl disable --now xray-warp-guard.path 2>/dev/null || true
            systemctl stop xray-warp-guard.service 2>/dev/null || true
            rm -f "$GUARD_PATH_UNIT" "$GUARD_SVC_UNIT"
            systemctl daemon-reload 2>/dev/null || true
            ok "自动守护已关闭并移除 xray-warp-guard.{path,service}"
            ;;
        status | *)
            if command -v systemctl >/dev/null 2>&1 && systemctl cat xray-warp-guard.path >/dev/null 2>&1; then
                if systemctl is-active --quiet xray-warp-guard.path; then ok "xray-warp-guard.path: active"; else warn "xray-warp-guard.path: 未激活（sudo xray-warp guard enable）"; fi
                journalctl -u xray-warp-guard.service -n 6 --no-pager 2>/dev/null | sed 's/^/  /' || true
            else
                log "自动守护未启用 → sudo xray-warp guard enable"
            fi
            ;;
    esac
}

# 一键修复所有适配（幂等、只在确有变化时写文件/重启）：
#   WARP ResolveStrategy=ipv4、Xray 的 warp-out 出站+Gemini/Google 分流规则、
#   WS 入站的 heartbeatPeriod+嗅探 quic、233boy 菜单 hook、守护单元刷新
cmd_repair() {
    local dry=0 no_restart=0 arg
    while [ $# -gt 0 ]; do
        arg="$1"
        case "$arg" in
            --quiet | -q) QUIET=1 ;;
            --dry-run) dry=1 ;;
            --no-restart) no_restart=1 ;;
            --force) FORCE_REWRITE=1 ;;
            *) die "未知选项: $arg（repair 支持 --quiet --dry-run --no-restart --force）" ;;
        esac
        shift
    done
    need_root
    need_cmd jq
    [ -f "$XRAY_CONF" ] || die "找不到 $XRAY_CONF（本工具适配 233boy/Xray 默认布局）"
    detect_xray_bin || die "没找到 Xray core 二进制（可用 XRAY_BIN=/path/to/xray 指定）"
    local tmpdir; tmpdir=$(mktemp -d) || die "mktemp 失败"
    local warp_changed=0 xray_changed=0 patch_failed=0 menu_changed=0 guard_changed=0 rc
    local -a notes=()

    # ---- 1) WARP: wireproxy 解析策略应为 ipv4（双栈默认优先 v6 会导致 Gemini IP≠IP） ----
    local conf="${WARP_DIR}/wireproxy.conf"
    local cur_strategy=""
    [ -f "$conf" ] && cur_strategy=$(sed -n 's/^[[:space:]]*ResolveStrategy[[:space:]]*=[[:space:]]*//p' "$conf" | head -n 1 | tr -d '[:space:]')
    if [ "$dry" = 1 ]; then
        if [ ! -f "$conf" ] && [ -f "${WARP_DIR}/wgcf-profile.conf" ]; then
            notes+=("[dry-run] 将重新生成 ${conf}（[Resolve] ResolveStrategy = ${WARP_RESOLVE_STRATEGY}）")
        elif [ -f "$conf" ] && [ "$cur_strategy" != "$WARP_RESOLVE_STRATEGY" ]; then
            notes+=("[dry-run] 将把 wireproxy.conf 的 ResolveStrategy 从 '${cur_strategy:-<空>}' 改为 ${WARP_RESOLVE_STRATEGY}")
        fi
    else
        if [ ! -f "$conf" ] && [ -f "${WARP_DIR}/wgcf-profile.conf" ]; then
            if gen_wireproxy_conf; then warp_changed=1; notes+=("已生成 ${conf}（ResolveStrategy = ${WARP_RESOLVE_STRATEGY}）"); fi
        elif [ -f "$conf" ]; then
            rc=0; strategy_ensure "$WARP_RESOLVE_STRATEGY" || rc=$?
            if [ "$rc" = 2 ]; then rm -rf "$tmpdir"; die "更新 wireproxy.conf 解析策略失败"; fi
            if [ "$rc" = 0 ]; then warp_changed=1; notes+=("wireproxy.conf: ResolveStrategy 已修正为 ${WARP_RESOLVE_STRATEGY}"); fi
        fi
        if [ -x "$WP_BIN" ] && [ -f "$conf" ] && [ ! -f "$WARP_SERVICE_FILE" ] && command -v systemctl >/dev/null 2>&1; then
            write_warp_service
            systemctl enable "$WARP_SERVICE" >/dev/null 2>&1 || true
            warp_changed=1
            notes+=("已重建 WARP systemd 服务 ${WARP_SERVICE}")
        fi
    fi

    # ---- 2) Xray 主配置：warp-out 出站 + Gemini/Google 分流规则 ----
    # 未安装 WARP 时不要打分流补丁：那会把 Google 流量指向不存在的 127.0.0.1:40000
    local warp_present=0
    if [ -f "$conf" ] || [ -f "${WARP_DIR}/wgcf-profile.conf" ] || [ -f "$WARP_SERVICE_FILE" ]; then warp_present=1; fi
    local patched="${tmpdir}/patched.json"
    if [ "$warp_present" != 1 ]; then
        [ "$QUIET" = 1 ] || warn "未检测到 WARP 安装（${WARP_DIR}），跳过 Xray 分流补丁；只打分流补丁可用: xray-warp patch"
    elif xray_build_patched "$patched"; then
        if [ "$FORCE_REWRITE" = 1 ] || ! json_same "$XRAY_CONF" "$patched"; then
            if [ "$dry" = 1 ]; then
                notes+=("[dry-run] 将补回 ${XRAY_CONF} 的 warp-out 出站/分流规则（规则级别 ${PATCH_LEVEL}）")
            else
                cp -a "$XRAY_CONF" "${tmpdir}/config.orig" || { rm -rf "$tmpdir"; die "备份主配置失败"; }
                cp -a "$XRAY_CONF" "${XRAY_CONF}.bak.$(date +%Y%m%d-%H%M%S)" 2>/dev/null || true
                if ! cat "$patched" > "$XRAY_CONF"; then
                    cat "${tmpdir}/config.orig" > "$XRAY_CONF"
                    rm -rf "$tmpdir"; die "写入 ${XRAY_CONF} 失败，已还原"
                fi
                xray_changed=1
                notes+=("${XRAY_CONF}: 已补回 warp-out 出站/分流规则（规则级别 ${PATCH_LEVEL}）")
            fi
        fi
    else
        patch_failed=1
        warn "Xray 分流补丁生成失败（geosite 降级后仍未通过校验）：$(printf '%s' "${XRAY_TEST_ERR:-}" | tail -n 1)"
    fi

    # ---- 3) WS 入站心跳（233boy fix/change 重写配置后会丢） ----
    if [ "$dry" = 1 ]; then
        rc=0; ws_needs_fix || rc=$?
        if [ "$rc" = 0 ]; then notes+=("[dry-run] 将给 WS 入站补 heartbeatPeriod=${WARP_WS_HEARTBEAT} 与嗅探 quic"); fi
    else
        rc=0; ws_apply "$WARP_WS_HEARTBEAT" "${tmpdir}/ws" || rc=$?
        if [ "$rc" = 2 ]; then
            ws_restore "${tmpdir}/ws"
            if [ -f "${tmpdir}/config.orig" ]; then cat "${tmpdir}/config.orig" > "$XRAY_CONF"; fi
            rm -rf "$tmpdir"; die "处理 WS 入站配置失败，已恢复本次修改"
        fi
        if [ "$rc" = 0 ]; then
            xray_changed=1
            notes+=("WS 入站: 已补回 heartbeatPeriod=${WARP_WS_HEARTBEAT} 与嗅探 quic")
        fi
    fi

    # ---- 4) 233boy 管理脚本：重新注入 WARP 菜单 hook（update sh 覆盖脚本后丢失） ----
    if [ -f "${XRAY_SH_DIR}/src/core.sh" ]; then
        if ! grep -q '# >>> xray-warp-sh hook >>>' "${XRAY_SH_DIR}/src/core.sh" 2>/dev/null; then
            if [ "$dry" = 1 ]; then
                notes+=("[dry-run] 将重新注入 233boy 菜单 hook（integrate）")
            else
                local iout
                iout=$(_warp_integrate_py integrate 2>&1 || true)
                if grep -q '# >>> xray-warp-sh hook >>>' "${XRAY_SH_DIR}/src/core.sh" 2>/dev/null; then
                    menu_changed=1; notes+=("233boy 菜单: 已重新注入 hook（WARP 解锁分流第 11 项 / xray warp）")
                else
                    warn "233boy 菜单注入失败: $(printf '%s' "$iout" | tail -n 1)"
                fi
            fi
        fi
    fi

    if [ "$dry" = 1 ]; then
        rm -rf "$tmpdir"
        if [ "${#notes[@]}" = 0 ]; then ok "[dry-run] 没有需要修复的项目，一切已是最新"; else log "[dry-run] 将执行以下修复（未做任何修改）:"; for n in "${notes[@]}"; do log "  - $n"; done; fi
        return 0
    fi

    # ---- 5) 统一校验；失败回滚全部 Xray 侧改动 ----
    if [ "$xray_changed" = 1 ]; then
        if ! "$XRAY_BIN" run -test -config "$XRAY_CONF" -confdir "$XRAY_CONF_DIR" >/dev/null 2>&1; then
            err "修复后的 Xray 配置未通过校验，回滚本次改动"
            if [ -f "${tmpdir}/config.orig" ]; then cat "${tmpdir}/config.orig" > "$XRAY_CONF"; fi
            ws_restore "${tmpdir}/ws"
            rm -rf "$tmpdir"
            exit 1
        fi
    fi

    # ---- 6) 按需重启 ----
    if [ "$no_restart" = 1 ]; then
        if [ "$xray_changed" = 1 ] || [ "$warp_changed" = 1 ]; then
            notes+=("（已指定 --no-restart，稍后手动重启 xray / ${WARP_SERVICE}）")
        fi
    else
        if [ "$xray_changed" = 1 ]; then
            if ! restart_xray_checked; then
                err "xray 重启失败，回滚本次改动..."
                if [ -f "${tmpdir}/config.orig" ]; then cat "${tmpdir}/config.orig" > "$XRAY_CONF"; fi
                ws_restore "${tmpdir}/ws"
                systemctl restart xray 2>/dev/null || true
                rm -rf "$tmpdir"
                exit 1
            fi
        fi
        if [ "$warp_changed" = 1 ] && command -v systemctl >/dev/null 2>&1 && systemctl cat "$WARP_SERVICE" >/dev/null 2>&1; then
            systemctl restart "$WARP_SERVICE" || warn "WARP 重启失败，请查看 journalctl -u ${WARP_SERVICE} -n 30 --no-pager"
            wait_warp_port || warn "WARP 重启后未监听 127.0.0.1:${SOCKS_PORT}"
            WARP_TRACE=""; wait_warp_trace || true
            print_warp_summary
        fi
    fi
    rm -rf "$tmpdir"

    # ---- 7) 守护单元刷新（新增入站文件后把新文件纳入监视） ----
    if [ -f "$GUARD_PATH_UNIT" ] && command -v systemctl >/dev/null 2>&1; then
        rc=0; guard_sync_units || rc=$?
        if [ "$rc" = 0 ]; then
            systemctl daemon-reload 2>/dev/null || true
            systemctl try-restart xray-warp-guard.path 2>/dev/null || true
            guard_changed=1
        fi
    fi

    if [ "${#notes[@]}" = 0 ]; then
        [ "$QUIET" = 1 ] || ok "没有需要修复的项目，一切已是最新"
    else
        for n in "${notes[@]}"; do log "repair: $n"; done
        [ "$QUIET" = 1 ] || ok "repair 完成（Xray 改动=${xray_changed}，WARP 改动=${warp_changed}，菜单改动=${menu_changed}，守护刷新=${guard_changed}）"
    fi
    [ "$patch_failed" = 0 ] || return 1
    return 0
}

# =============================================================================
# 233boy/Xray 管理脚本的安装、升级与内置快照（离线可用）
#   - 上游 233boy/Xray（GPL-3.0）仓库：https://github.com/233boy/Xray
#   - 本仓库 vendor/233boy-xray/ 是其 release 的原样快照，装到
#     /usr/local/share/xray-warp-sh/vendor/233boy-xray（由 install.sh 复制）。
#   - 默认走上游最新 release；上游不可达（仓库消失/网络受限）时自动回退内置快照，
#     也可显式 --vendored 离线安装/恢复。两种来源都只替换 /etc/xray/sh，
#     不碰 /etc/xray/config.json、/etc/xray/conf、/etc/xray/bin、systemd unit、Caddy、证书。
# =============================================================================

# 定位内置快照目录；找到则设置全局 VENDOR_DIR
find_vendor_dir() {
    local c
    for c in "$XRAY_WARP_VENDOR_DIR" "${SELF_DIR}/vendor/233boy-xray" "${SELF_DIR}/../vendor/233boy-xray"; do
        [ -n "$c" ] || continue
        if [ -f "$c/xray.sh" ] && [ -f "$c/src/core.sh" ] && [ -f "$c/src/init.sh" ]; then
            VENDOR_DIR="$c"
            return 0
        fi
    done
    return 1
}

vendor_version() {
    local v=""
    if [ -n "$VENDOR_DIR" ] && [ -f "$VENDOR_DIR/VERSION" ]; then
        v=$(sed -n 's/^version:[[:space:]]*//p' "$VENDOR_DIR/VERSION" | head -n 1)
    fi
    printf '%s' "${v:-内置快照}"
}

extract_zip() { # $1=zip 路径 $2=目标目录
    mkdir -p "$2" || return 1
    if command -v unzip >/dev/null 2>&1; then
        unzip -qo "$1" -d "$2"
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import zipfile, sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$1" "$2"
    else
        warn "缺少 unzip 和 python3，无法解压 code.zip"
        return 1
    fi
}

locate_233boy_root() { # $1=解压根目录；成功时输出脚本树根路径
    local base="$1" cand
    if [ -f "$base/src/core.sh" ] && [ -f "$base/xray.sh" ]; then
        printf '%s\n' "$base"
        return 0
    fi
    cand=$(find "$base" -maxdepth 3 -type f -path '*/src/core.sh' -print -quit 2>/dev/null || true)
    if [ -n "$cand" ]; then
        dirname "$(dirname "$cand")"
        return 0
    fi
    return 1
}

# 把已解压好的脚本树 $1 安装到 $XRAY_SH_DIR（来源标签 $2）；校验不过自动回滚
install_233boy_tree() {
    local root="$1" label="$2"
    local f rel bak="" okv base_ok=0

    for f in "$root"/*.sh "$root"/src/*.sh; do
        [ -f "$f" ] || continue
        bash -n "$f" || die "脚本语法校验失败: $f"
    done

    if [ -d "$XRAY_SH_DIR" ]; then
        bak="${XRAY_SH_DIR}.bak.$(date +%Y%m%d-%H%M%S)"
        if [ -e "$bak" ]; then bak="${bak}.$$"; fi
        cp -a "$XRAY_SH_DIR" "$bak" || die "备份 ${XRAY_SH_DIR} 失败"
        "$XRAY_SH_DIR/xray.sh" version >/dev/null 2>&1 && base_ok=1
        log "旧脚本已备份: $bak"
        rm -rf "$XRAY_SH_DIR/src"
    else
        mkdir -p "$XRAY_SH_DIR" || die "无法创建 $XRAY_SH_DIR"
        log "本机没有 ${XRAY_SH_DIR}，将全新安装 233boy/Xray 管理脚本"
    fi

    local tmplist="${TMPDIR:-/tmp}/xray-warp-filelist.$$"
    ( cd "$root" && find . -type f -print > "$tmplist" ) || { rm -f "$tmplist"; die "列出脚本文件失败"; }
    while IFS= read -r rel; do
        rel="${rel#./}"
        mkdir -p "$XRAY_SH_DIR/$(dirname "$rel")" || { rm -f "$tmplist"; die "创建目录失败: $rel"; }
        cp -a "$root/$rel" "$XRAY_SH_DIR/$rel" || { rm -f "$tmplist"; die "复制脚本失败: $rel"; }
    done < "$tmplist"
    rm -f "$tmplist"
    chmod +x "$XRAY_SH_DIR/xray.sh" "$XRAY_SH_DIR/install.sh" 2>/dev/null || true

    if [ ! -e "$XRAY_MGR_BIN" ] && [ ! -L "$XRAY_MGR_BIN" ]; then
        mkdir -p "$(dirname "$XRAY_MGR_BIN")" 2>/dev/null || true
        ln -sf "$XRAY_SH_DIR/xray.sh" "$XRAY_MGR_BIN" 2>/dev/null \
            && log "已建立命令入口: $XRAY_MGR_BIN → ${XRAY_SH_DIR}/xray.sh"
    fi

    okv=1
    bash -n "$XRAY_SH_DIR/xray.sh" || okv=0
    bash -n "$XRAY_SH_DIR/src/core.sh" || okv=0
    [ -f "$XRAY_SH_DIR/src/init.sh" ] || okv=0
    if [ "$okv" = 1 ] && [ "$base_ok" = 1 ] && ! "$XRAY_SH_DIR/xray.sh" version >/dev/null 2>&1; then
        okv=0
    fi
    if [ "$okv" != 1 ]; then
        if [ -n "$bak" ]; then
            rm -rf "$XRAY_SH_DIR"
            cp -a "$bak" "$XRAY_SH_DIR"
            die "新脚本未通过校验，已回滚 ${XRAY_SH_DIR}（备份: $bak）"
        fi
        die "新脚本未通过校验（本次为全新安装，无回滚点）。请检查来源目录: $root"
    fi
    ok "233boy/Xray 管理脚本已就位: ${label}（目录: ${XRAY_SH_DIR}）"
}

# 安装/升级 233boy/Xray 管理脚本：默认上游最新，失败自动回退内置快照
cmd_upgrade_sh() {
    local mode="auto" tag="" arg
    while [ $# -gt 0 ]; do
        arg="$1"
        case "$arg" in
            --vendored | --local | --offline) mode="local" ;;
            --upstream | --remote) mode="remote" ;;
            --tag) shift; tag="${1:-}" ;;
            -h | --help) cmd_help upgrade-sh; return 0 ;;
            v[0-9]* | [0-9]*) tag="$arg" ;;
            *) die "未知参数: $arg（用法: xray-warp upgrade-sh [--vendored|--upstream] [标签|-v 标签]）" ;;
        esac
        shift
    done
    need_root

    local tmp="" root="" label=""
    if [ "$mode" != "local" ]; then
        need_cmd curl
        [ -n "$tag" ] || tag=$(github_latest_tag "https://api.github.com/repos/233boy/Xray/releases/latest" || true)
        if [ -n "$tag" ]; then
            tmp=$(mktemp -d) || die "mktemp 失败"
            log "尝试从上游获取 233boy/Xray 脚本 ${tag} ..."
            if curl -fsSL --connect-timeout 10 --max-time 120 -o "$tmp/code.zip" \
                "https://github.com/233boy/Xray/releases/download/${tag}/code.zip" \
                && extract_zip "$tmp/code.zip" "$tmp/extract"; then
                root=$(locate_233boy_root "$tmp/extract" || true)
            fi
        fi
        if [ -z "$root" ]; then
            if [ "$mode" = "remote" ]; then
                [ -n "$tmp" ] && rm -rf "$tmp"
                die "从上游获取失败（tag=${tag:-未知}）。可改用内置快照: xray-warp upgrade-sh --vendored"
            fi
            warn "无法从上游获取 233boy/Xray 脚本（仓库消失/网络受限），改用内置快照..."
        fi
    fi

    if [ -z "$root" ]; then
        [ -n "$tmp" ] && rm -rf "$tmp"
        find_vendor_dir || die "未找到内置 233boy/Xray 快照。请设置 XRAY_WARP_VENDOR_DIR，或先运行 install.sh 把快照装到 ${XRAY_WARP_VENDOR_DIR}"
        root="$VENDOR_DIR"
        label="vendor $(vendor_version)"
    else
        label="upstream ${tag}"
    fi

    install_233boy_tree "$root" "$label"
    [ -n "$tmp" ] && rm -rf "$tmp"

    log "重新注入 xray-warp 适配（分流规则 / WS 心跳 / 菜单 hook）..."
    QUIET=0
    cmd_repair
}

# 内置快照的状态与完整性校验
cmd_vendor() {
    local act="${1:-status}"
    if ! find_vendor_dir; then
        warn "未找到内置 233boy/Xray 快照（查找顺序: ${XRAY_WARP_VENDOR_DIR}、${SELF_DIR}/vendor/233boy-xray）"
        log "请先运行 install.sh（会把 vendor/233boy-xray 复制到 ${XRAY_WARP_VENDOR_DIR}），或在仓库目录里直接执行本脚本"
        return 1
    fi
    log "233boy 快照: $VENDOR_DIR"
    [ -f "$VENDOR_DIR/VERSION" ] && sed 's/^/  /' "$VENDOR_DIR/VERSION"
    if find_cateacc_dir; then
        log "CatEacc 快照: ${CATEACC_DIR}/warp-unlock.sh"
        [ -f "$CATEACC_DIR/VERSION" ] && grep -E '^(upstream|upstream_commit|sha256|license):' "$CATEACC_DIR/VERSION" | sed 's/^/  /'
    fi
    if [ "$act" = "check" ]; then
        if [ -f "$VENDOR_DIR/SHA256SUMS" ] && command -v sha256sum >/dev/null 2>&1; then
            if ( cd "$VENDOR_DIR" && sha256sum -c --quiet SHA256SUMS ); then
                ok "快照文件完整性校验通过（SHA256SUMS）"
            else
                warn "快照文件校验失败，可能被改动；可重新执行 install.sh"
                return 1
            fi
        else
            warn "缺少 sha256sum 或 SHA256SUMS，跳过校验"
        fi
        if find_cateacc_dir && [ -f "$CATEACC_DIR/SHA256SUMS" ] && command -v sha256sum >/dev/null 2>&1; then
            if ( cd "$CATEACC_DIR" && sha256sum -c --quiet SHA256SUMS ); then
                ok "CatEacc warp-unlock 快照校验通过（SHA256SUMS）"
            else
                warn "CatEacc warp-unlock 快照校验失败，可能被改动；可重新执行 install.sh 或 sync"
                return 1
            fi
        fi
        [ -d "$XRAY_SH_DIR" ] && log "当前已安装脚本版本: $(sed -n 's/^is_sh_ver=//p' "$XRAY_SH_DIR/xray.sh" 2>/dev/null | head -n 1)"
    fi
    return 0
}

# 透传 233boy 管理脚本命令（如: xray-warp x status / xray-warp x update core / xray-warp x log）
cmd_xray_passthrough() {
    if [ -x "$XRAY_MGR_BIN" ]; then exec "$XRAY_MGR_BIN" "$@"; fi
    if [ -x "${XRAY_SH_DIR}/xray.sh" ]; then exec "${XRAY_SH_DIR}/xray.sh" "$@"; fi
    die "未找到 233boy 管理脚本 $XRAY_MGR_BIN"
}

# 通过 233boy 自身更新 core/sh/dat，然后自动 repair 补回适配（融合管理入口）
cmd_update() {
    need_root
    local what="${1:-core}"
    [ $# -gt 0 ] && shift
    [ -x "$XRAY_MGR_BIN" ] || die "未找到 233boy 管理脚本 $XRAY_MGR_BIN"
    "$XRAY_MGR_BIN" update "$what" "$@" || die "xray update ${what} 失败"
    sleep 2
    log "更新完成，自动执行 repair 补回 xray-warp 适配..."
    QUIET=0
    cmd_repair
}

cmd_restart() {
    need_root
    local what="${1:-all}"
    case "$what" in
        xray)
            restart_xray_checked || die "xray 重启失败"
            ;;
        warp)
            systemctl restart "$WARP_SERVICE" || die "WARP 重启失败"
            wait_warp_port || die "WARP 重启后未监听 127.0.0.1:${SOCKS_PORT}"
            ok "WARP 已重启"
            ;;
        all)
            restart_xray_checked || die "xray 重启失败"
            systemctl restart "$WARP_SERVICE" || die "WARP 重启失败"
            wait_warp_port || die "WARP 重启后未监听 127.0.0.1:${SOCKS_PORT}"
            ok "WARP 已重启"
            ;;
        *) die "用法: xray-warp restart [all|xray|warp]" ;;
    esac
}

# =============================================================================
# 第四部分：状态 / 自检 / 菜单 / 入口
# =============================================================================

ws_heartbeat_report() {
    local f cnt bad total=0 bad_total=0
    [ -d "$XRAY_CONF_DIR" ] || return 0
    for f in "$XRAY_CONF_DIR"/*.json; do
        [ -f "$f" ] || continue
        cnt=$(jq '[ (.inbounds // [])[] | select((.streamSettings.network // "") == "ws") ] | length' "$f" 2>/dev/null || echo 0)
        [ "${cnt:-0}" -gt 0 ] || continue
        bad=$(jq '[ (.inbounds // [])[] | select((.streamSettings.network // "") == "ws") | select((.streamSettings.wsSettings.heartbeatPeriod // 0) == 0) ] | length' "$f" 2>/dev/null || echo 0)
        total=$((total + cnt)); bad_total=$((bad_total + ${bad:-0}))
    done
    if [ "$total" -gt 0 ]; then
        if [ "$bad_total" -gt 0 ]; then
            warn "WS 入站心跳: 共 ${total} 个 WS 入站，其中 ${bad_total} 个缺 heartbeatPeriod（233boy fix/change 重写配置后会丢）→ sudo xray-warp repair"
        else
            ok "WS 入站心跳: 共 ${total} 个 WS 入站，均已设置 heartbeatPeriod"
        fi
    else
        log "WS 入站心跳: 没有 WS 入站"
    fi
}

guard_report() {
    if command -v systemctl >/dev/null 2>&1 && systemctl cat xray-warp-guard.path >/dev/null 2>&1; then
        if systemctl is-active --quiet xray-warp-guard.path; then
            ok "自动守护 guard: active（233boy 升级/改配置后自动 repair）"
        else
            warn "自动守护 guard: 已安装但未激活 → sudo xray-warp guard enable"
        fi
    else
        log "自动守护 guard: 未启用 → sudo xray-warp guard enable"
    fi
}

cmd_status() {
    echo
    log "${C_C}==== Cloudflare WARP ====${C_R}"
    if command -v systemctl >/dev/null 2>&1; then
        if svc_active; then ok "服务 ${WARP_SERVICE}: active"; else warn "服务 ${WARP_SERVICE}: 未运行（journalctl -u ${WARP_SERVICE} -n 30 --no-pager 查看原因）"; fi
    fi
    [ -f "${WARP_DIR}/wireproxy.conf" ] || warn "未找到 ${WARP_DIR}/wireproxy.conf（还没安装 WARP）"
    WARP_TRACE=""
    if svc_active; then WARP_TRACE=$(trace_get || true); fi
    print_warp_summary
    echo
    log "${C_C}==== Xray（233boy 布局）====${C_R}"
    if [ -f "$XRAY_CONF" ]; then
        log "主配置: $XRAY_CONF"
        if detect_xray_bin >/dev/null 2>&1; then
            log "xray core: $("$XRAY_BIN" version 2>/dev/null | head -n 1)"
        fi
        if [ -f "$XRAY_SH_DIR/xray.sh" ]; then
            log "233boy 脚本: $(sed -n 's/^is_sh_ver=//p' "$XRAY_SH_DIR/xray.sh" | head -n 1)"
        fi
        local n_out n_rule
        n_out=$(jq --arg t "$WARP_TAG" '[.outbounds[]? | select(.tag == $t)] | length' "$XRAY_CONF" 2>/dev/null || echo 0)
        n_rule=$(jq --arg t "$WARP_TAG" '[.routing.rules[]? | select(.outboundTag == $t)] | length' "$XRAY_CONF" 2>/dev/null || echo 0)
        if [ "${n_out:-0}" -ge 1 ] && [ "${n_rule:-0}" -ge 1 ]; then
            ok "分流补丁已就位: 出站 ${WARP_TAG} ×${n_out}，路由规则 ×${n_rule}"
        else
            warn "尚未应用分流补丁（出站×${n_out:-0}，规则×${n_rule:-0}）→ 执行: sudo xray-warp repair"
        fi
        jq -r '[.routing.rules[]? | select(.outboundTag == "'"$WARP_TAG"'") | .domain[]? | select(startswith("geosite:"))] | unique | join(", ")' "$XRAY_CONF" 2>/dev/null \
            | sed 's/^/   使用的 geosite 分类: /' | grep -v '分类: $' || true
        log "   当前分流档位: $(xray_profile_value)（$(xray_profile_desc "$(xray_profile_value)")）"
    else
        warn "未找到 $XRAY_CONF"
    fi
    [ -d "$XRAY_CONF_DIR" ] && ws_heartbeat_report
    if [ -d "$XRAY_SH_DIR/src" ]; then
        if grep -q '# >>> xray-warp-sh hook >>>' "$XRAY_SH_DIR/src/core.sh" 2>/dev/null; then
            ok "233boy 菜单接入: 已接入（主菜单第 11 项「WARP 解锁分流」 / 命令: xray warp）"
        else
            warn "233boy 菜单接入: 未接入 → 执行: sudo xray-warp integrate（或 sudo xray-warp repair）"
        fi
    fi
    if find_vendor_dir; then
        log "内置 233boy 脚本快照: ${VENDOR_DIR}（$(vendor_version)）"
    else
        warn "未找到内置 233boy 脚本快照（install.sh 会装到 ${XRAY_WARP_VENDOR_DIR}）"
    fi
    if find_cateacc_dir; then
        log "内置 CatEacc warp-unlock 快照: ${CATEACC_DIR}/warp-unlock.sh（可用 xray-warp warp-upstream status）"
    else
        warn "未找到 CatEacc warp-unlock 快照（${XRAY_WARP_CATEACC_DIR}）"
    fi
    guard_report
}

cmd_verify() {
    echo
    log "${C_C}==== 1) WARP 出口（连续 3 次，应始终是同一个 IPv4）====${C_R}"
    local i t ip
    for i in 1 2 3; do
        t=$(trace_get || true)
        ip=$(trace_field "$t" ip)
        if [ -n "$ip" ]; then log "  #$i ip=${ip}  loc=$(trace_field "$t" loc)  warp=$(trace_field "$t" warp)"; else warn "  #$i 取不到 trace"; fi
    done
    if [ -n "${ip:-}" ] && [[ "$ip" == *:* ]]; then warn "出口仍是 IPv6 → 执行: sudo xray-warp strategy ipv4"; fi

    echo
    log "${C_C}==== 2) WARP 服务端配置 ====${C_R}"
    grep -nE '^[[:space:]]*(ResolveStrategy|Address|AllowedIPs)' "${WARP_DIR}/wireproxy.conf" 2>/dev/null | sed 's/^/  /' || warn "读不到 ${WARP_DIR}/wireproxy.conf"
    systemctl is-active "$WARP_SERVICE" >/dev/null 2>&1 && ok "${WARP_SERVICE} active" || warn "${WARP_SERVICE} 未运行"
    (ss -ltnp 2>/dev/null | grep -E ":${SOCKS_PORT}[[:space:]]" | sed 's/^/  /') || true

    echo
    log "${C_C}==== 3) Xray 配置与分流 ====${C_R}"
    if detect_xray_bin; then
        log "core: $XRAY_BIN ($("$XRAY_BIN" version 2>/dev/null | head -n 1))"
        if "$XRAY_BIN" run -test -config "$XRAY_CONF" -confdir "$XRAY_CONF_DIR" >"/tmp/xray-warp-test.$$" 2>&1; then
            ok "xray -test: Configuration OK."
        else
            warn "xray -test 未通过:"; tail -n 5 "/tmp/xray-warp-test.$$" | sed 's/^/  /'
        fi
        rm -f "/tmp/xray-warp-test.$$"
    else
        warn "没找到 Xray core 二进制"
    fi
    xray_summary 2>/dev/null | sed 's/^/  /'

    echo
    log "${C_C}==== 3.5) WS 心跳 / 自动守护 ====${C_R}"
    ws_heartbeat_report
    guard_report

    echo
    log "${C_C}==== 4) 最近命中 ${WARP_TAG} 的访问（需已有访问记录）====${C_R}"
    if [ -f /var/log/xray/access.log ]; then
        grep -a ">> ${WARP_TAG}\]" /var/log/xray/access.log | tail -n 3 | cut -c1-200 | sed 's/^/  /' || true
        log "（若为空：用客户端以 Gemini 访问一次后再看，或执行 tail -f /var/log/xray/access.log）"
    else
        log "找不到 /var/log/xray/access.log（可能关闭了访问日志）"
    fi
    echo
    log "若出口唯一 IPv4、规则命中 ${WARP_TAG} 仍无法访问 Gemini："
    log "  1) 换一个客户端里连接 Cloudflare 的优选 IP（调测中 WS 最终就是这样跑通的）"
    log "  2) 无痕窗口重新登录，且同一会话不要混用多个节点"
    log "  3) WS 经橙云可执行: sudo xray-warp ws-heartbeat ${WARP_WS_HEARTBEAT}"
    log "  4) 升级过 233boy 之后先 sudo xray-warp repair（或开启 guard 自动修复）"
}

# =============================================================================
# 上游快照：同步（跟进上游更新）与直通运行（沿用上游脚本）
#   - vendor/233boy-xray        : 233boy/Xray release 原样快照（GPL-3.0）
#   - vendor/cateacc-warp-unlock: CatEacc/vps-xray-runbook 的 warp-unlock.sh（MIT）
#   本工具的 WARP 逻辑已按调测结果改写（ResolveStrategy、幂等 repair 等），
#   上游脚本只作为“仍可取用/可比对/可直通运行”的兜底，不再是运行依赖。
# =============================================================================

find_cateacc_dir() {
    local c
    for c in "$XRAY_WARP_CATEACC_DIR" "${SELF_DIR}/vendor/cateacc-warp-unlock" "${SELF_DIR}/../vendor/cateacc-warp-unlock" "${VENDOR_DIR:-}/../cateacc-warp-unlock"; do
        [ -n "$c" ] || continue
        if [ -f "$c/warp-unlock.sh" ]; then
            CATEACC_DIR="$c"
            return 0
        fi
    done
    return 1
}

# 把上游最新代码同步进本地仓库副本的 vendor/（不改变运行逻辑，只是保留快照）
cmd_sync() {
    local only="all" dry=0 dest="" c
    while [ $# -gt 0 ]; do
        case "$1" in
            --only) shift; only="${1:-all}" ;;
            --dest) shift; dest="${1:-}" ;;
            --dry-run) dry=1 ;;
            -h | --help) cmd_help sync; return 0 ;;
            *) die "未知参数: $1（sync 支持 --only all|233boy|cateacc --dest 目录 --dry-run）" ;;
        esac
        shift || true
    done
    need_cmd curl
    if [ -z "$dest" ]; then
        for c in "$XRAY_WARP_REPO_DIR" "$SELF_DIR" "$PWD"; do
            [ -n "$c" ] || continue
            if [ -d "$c/vendor" ]; then dest="$c"; break; fi
        done
    fi
    [ -n "$dest" ] && [ -d "$dest/vendor" ] || die "找不到仓库副本的 vendor 目录。请先 cd 到 xray-warp-sh 仓库目录，或用 --dest /path 指定"

    local tmp; tmp=$(mktemp -d) || die "mktemp 失败"
    local changed=0

    if [ "$only" = "all" ] || [ "$only" = "cateacc" ]; then
        log "同步上游 CatEacc/vps-xray-runbook 的 warp-unlock.sh ..."
        local raw="https://raw.githubusercontent.com/CatEacc/vps-xray-runbook/main"
        local sha=""
        if curl -fsSL --max-time 60 -o "$tmp/warp-unlock.sh" "$raw/warp-unlock.sh"; then
            curl -fsSL --max-time 60 -o "$tmp/LICENSE" "$raw/LICENSE" || warn "上游 LICENSE 下载失败"
            sha=$(curl -fsSL --max-time 30 "$raw/warp-unlock.sh" 2>/dev/null | sha256sum | cut -d' ' -f1)
            local cur=""
            if [ -f "$dest/vendor/cateacc-warp-unlock/warp-unlock.sh" ]; then
                cur=$(sha256sum "$dest/vendor/cateacc-warp-unlock/warp-unlock.sh" | cut -d' ' -f1)
            fi
            if [ "$dry" = 1 ]; then
                if [ "$cur" = "$sha" ]; then log "[dry-run] warp-unlock.sh 已是最新"; else warn "[dry-run] warp-unlock.sh 有更新（sha ${cur:0:12}… → ${sha:0:12}…）"; fi
            else
                mkdir -p "$dest/vendor/cateacc-warp-unlock"
                cp -f "$tmp/warp-unlock.sh" "$dest/vendor/cateacc-warp-unlock/warp-unlock.sh"
                [ -f "$tmp/LICENSE" ] && cp -f "$tmp/LICENSE" "$dest/vendor/cateacc-warp-unlock/LICENSE"
                local lc
                lc=$(curl -fsSL --max-time 30 "https://api.github.com/repos/CatEacc/vps-xray-runbook/commits?path=warp-unlock.sh&per_page=1" | grep -m1 '"sha"' | cut -d'"' -f4)
                cat > "$dest/vendor/cateacc-warp-unlock/VERSION" <<VEOF
upstream: CatEacc/vps-xray-runbook
upstream_repo: https://github.com/CatEacc/vps-xray-runbook
upstream_file: warp-unlock.sh
upstream_branch: main
upstream_commit: ${lc:-unknown}
sha256: ${sha}
vendored_at: $(date +%F)
license: MIT (see LICENSE in this directory and LICENSE.MIT at repo root)
note: 本工具的 WARP 逻辑基于该脚本改写（增加 [Resolve] ResolveStrategy 等修复），此快照仅用于比对与兜底
VEOF
                ( cd "$dest/vendor/cateacc-warp-unlock" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
                changed=1
                ok "已更新 vendor/cateacc-warp-unlock（sha256 ${sha:0:12}…）"
            fi
        else
            warn "warp-unlock.sh 下载失败，跳过"
        fi
    fi

    if [ "$only" = "all" ] || [ "$only" = "233boy" ]; then
        log "同步上游 233boy/Xray 管理脚本快照 ..."
        local tag; tag=$(github_latest_tag "https://api.github.com/repos/233boy/Xray/releases/latest" || true)
        if [ -z "$tag" ]; then
            warn "获取 233boy/Xray 最新版本失败，跳过"
        elif curl -fsSL --max-time 120 -o "$tmp/code.zip" "https://github.com/233boy/Xray/releases/download/${tag}/code.zip" \
            && extract_zip "$tmp/code.zip" "$tmp/extract"; then
            local root; root=$(locate_233boy_root "$tmp/extract" || true)
            if [ -z "$root" ]; then
                warn "code.zip 结构异常，跳过"
            else
                local old=""
                [ -f "$dest/vendor/233boy-xray/VERSION" ] && old=$(sed -n 's/^version:[[:space:]]*//p' "$dest/vendor/233boy-xray/VERSION" | head -n 1)
                if [ "$dry" = 1 ]; then
                    if [ "$old" = "$tag" ]; then log "[dry-run] 233boy 快照已是 $tag"; else warn "[dry-run] 233boy 快照可更新: ${old:-无} → $tag"; fi
                else
                    rm -rf "$dest/vendor/233boy-xray"
                    mkdir -p "$dest/vendor/233boy-xray"
                    ( cd "$root" && find . -type f -print ) | while IFS= read -r rel; do
                        rel="${rel#./}"
                        mkdir -p "$dest/vendor/233boy-xray/$(dirname "$rel")"
                        cp -a "$root/$rel" "$dest/vendor/233boy-xray/$rel"
                    done
                    local lc
                    lc=$(curl -fsSL --max-time 30 "https://api.github.com/repos/233boy/Xray/commits?per_page=1" | grep -m1 '"sha"' | cut -d'"' -f4)
                    cat > "$dest/vendor/233boy-xray/VERSION" <<VEOF
upstream: 233boy/Xray
upstream_repo: https://github.com/233boy/Xray
version: ${tag}
release_url: https://github.com/233boy/Xray/releases/tag/${tag}
default_branch_commit: ${lc:-unknown}
vendored_at: $(date +%F)
license: GPL-3.0 (see LICENSE in this directory)
note: 上游 release code.zip 的原样快照；安装/升级请用 xray-warp upgrade-sh（会随后自动 repair 注入适配）
VEOF
                    ( cd "$dest/vendor/233boy-xray" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )
                    changed=1
                    ok "已更新 vendor/233boy-xray → $tag"
                fi
            fi
        else
            warn "233boy code.zip 下载失败，跳过"
        fi
    fi

    rm -rf "$tmp"
    if [ "$dry" = 1 ]; then
        log "[dry-run] 未写入任何文件"
        return 0
    fi
    if [ "$changed" = 1 ] && [ -d "$dest/.git" ] && command -v git >/dev/null 2>&1; then
        log "仓库变更（可自行 git commit/push）:"
        git -C "$dest" status --short vendor | sed 's/^/  /'
    fi
    ok "同步完成"
}

# 直接运行上游 CatEacc warp-unlock.sh（保持与上游用法一致；跑完记得 repair）
cmd_warp_upstream() {
    find_cateacc_dir || die "未找到上游 warp-unlock.sh 快照（查找: ${XRAY_WARP_CATEACC_DIR} 或 vendor/cateacc-warp-unlock）"
    log "上游脚本: ${CATEACC_DIR}/warp-unlock.sh（MIT, CatEacc/vps-xray-runbook）"
    log "提示: 上游版本不会写入 [Resolve] ResolveStrategy；执行 enable 后请再运行 sudo xray-warp repair"
    exec bash "${CATEACC_DIR}/warp-unlock.sh" "$@"
}

HELP_TOPICS="install repair guard upgrade-sh vendor sync update x restart patch unpatch ws-heartbeat strategy profile integrate unintegrate status verify uninstall warp-install warp-upstream env files compat"

cmd_help() {
    local topic="${1:-}"
    case "$topic" in
        "")
            cat <<EOF
xray-warp-sh v${SCRIPT_VERSION} — 给 233boy/Xray 加 Cloudflare WARP 解锁分流（自带上游脚本快照，可离线）

安装 / 卸载
  install [--no-xray] [--no-restart] [--no-guard]
        一键：装 WARP + Xray 分流 + WS 心跳 + 233boy 菜单接入 + 自动守护
  uninstall [--purge] [--yes]
        关闭守护 + 撤销 Xray 补丁 + 卸载 WARP（--purge 连 wireproxy/wgcf 一起删）

233boy 升级后修复适配（重点）
  repair [--quiet] [--dry-run] [--no-restart] [--force]
        幂等补回：wireproxy ResolveStrategy=ipv4、warp-out 出站+Gemini 分流规则、
        WS 入站 heartbeatPeriod+quic、233boy 菜单 hook、守护单元刷新
  guard <enable|disable|status>
        systemd path 守护：/etc/xray 与 /etc/cateacc-warp 变化后自动 repair

233boy 管理脚本（上游可用就走上游，仓库没了走内置快照）
  upgrade-sh [--upstream|--vendored] [标签]
        安装/升级 /etc/xray/sh 的 233boy 管理脚本；只换脚本目录，不动配置/核心/证书
  vendor <status|check>
        查看/校验内置的两份上游快照（233boy-xray、cateacc-warp-unlock）
  sync [--only all|233boy|cateacc] [--dest 目录] [--dry-run]
        把上游最新版重新抓回仓库副本的 vendor/（维护者用）
  update [core|sh|dat]     走 233boy 自身更新，随后自动 repair
  x <233boy 参数...>       透传 233boy 命令（x status / x log / x url / x info ...）
  restart [all|xray|warp]  重启服务

WARP 与分流细项
  warp-install                    只安装/修复 WARP 服务（本项目的改写版）
  warp-upstream <子命令>          直通运行 CatEacc 原版 warp-unlock.sh（enable|status|uninstall）
  patch | unpatch [--no-restart]  只加/只撤 Xray 分流补丁
  ws-heartbeat [秒]               给 WS 入站加心跳与 quic 嗅探
  strategy <ipv4|ipv6|auto>       修改 WARP 解析策略（默认 ipv4，修复 Gemini IP≠IP）
  profile <show|set 档位>         选择哪些服务走 WARP: gemini | ai | streaming | all
  integrate | unintegrate         接入 / 撤销 233boy 主菜单第 11 项

查看
  status     WARP、Xray、WS 心跳、菜单、守护、快照一览
  verify     端到端自检（出口 IPv4 稳定性、xray -test、命中日志）
  menu       交互菜单
  help <主题>  单条命令详解，主题: ${HELP_TOPICS}
EOF
            ;;
        install)
            cat <<EOF
xray-warp install [--no-xray] [--no-restart] [--no-guard]
  1) 装/复用 wireproxy（v1.1.x，旧版自动升级）与 wgcf，注册免费 WARP（已有 wgcf-profile.conf 不重复注册）
  2) 生成 /etc/cateacc-warp/wireproxy.conf：SOCKS5 仅监听 127.0.0.1:WARP_PORT，并写入
     [Resolve] ResolveStrategy = ipv4（修复双栈出口导致 Gemini「IP A ≠ IP B」）
  3) 生成/启用 systemd 服务 cateacc-warp.service，等待端口与 warp=on 就绪
  4) 调用 repair：补 Xray 分流规则、WS 心跳、菜单 hook
  5) 默认开启 guard 自动守护（--no-guard 可跳过）
  前提：已装 233boy/Xray（/etc/xray/config.json 存在）。若不存在会跳过 Xray 侧步骤并提示。
EOF
            ;;
        repair)
            cat <<EOF
xray-warp repair [--quiet] [--dry-run] [--no-restart] [--force]
  幂等修复项（只在真有差异时写文件/重启，避免 systemd path 抖动）：
    - ${WARP_DIR}/wireproxy.conf 的 [Resolve] ResolveStrategy（默认 ipv4；conf 丢失则按 wgcf-profile 重新生成）
    - cateacc-warp.service 单元缺失时重建
    - ${XRAY_CONF} 的 warp-out 出站 + Gemini/Google 分流规则（geosite 不可用时自动降级）
    - ${XRAY_CONF_DIR}/VLESS-WS-*.json 的 streamSettings.wsSettings.heartbeatPeriod=${WARP_WS_HEARTBEAT} 与 sniffing destOverride 含 quic
    - ${XRAY_SH_DIR}/src/core.sh、help.sh 的菜单 hook（相当于 integrate）
    - 若已启用 guard，顺带刷新 path 单元的监视文件列表
  选项：--dry-run 只列将要改动；--no-restart 写完不重启；--force 即使一致也重写；--quiet 静默（守护服务用）
  安全：写前备份 *.bak.时间戳；xray run -test 失败或重启后非 active 自动回滚
EOF
            ;;
        guard)
            cat <<EOF
xray-warp guard <enable|disable|status>
  生成 /etc/systemd/system/xray-warp-guard.path + .service：
    PathModified 覆盖 ${XRAY_CONF}、${XRAY_CONF_DIR} 及其中每个 *.json、${XRAY_SH_DIR}/src、
    ${WARP_DIR}/wireproxy.conf、${WARP_DIR}/wgcf-profile.conf
  命中变化 → 自动执行 xray-warp repair --quiet（journalctl -u xray-warp-guard.service 看记录）
  用途：xray up / xray fix / xray change / xray update sh / warp-unlock.sh enable 之后自动补回适配
  自定义：ExecStart 里的路径取自 XRAY_WARP_BIN（默认 /usr/local/bin/xray-warp）
EOF
            ;;
        upgrade-sh)
            cat <<EOF
xray-warp upgrade-sh [--upstream|--vendored] [标签 | --tag 标签]
  --upstream（默认，失败自动回退快照）
      取 233boy/Xray 最新 release 的 code.zip（也可指定 v1.37 之类的标签）
  --vendored / --offline / --local
      使用内置快照 vendor/233boy-xray（上游仓库消失或本机无外网时可用），版本见 vendor status
  行为：只替换 ${XRAY_SH_DIR}（先备份为 ${XRAY_SH_DIR}.bak.时间戳），逐项 bash -n 校验，
        再做运行校验（旧脚本可运行时要求新脚本也能跑 version），不通过自动回滚；
        若 ${XRAY_MGR_BIN} 不存在会建立指向 xray.sh 的软链。
        完全不碰 /etc/xray/config.json、/etc/xray/conf、/etc/xray/bin、systemd unit、Caddy、证书。
  结束后自动执行 repair，重新注入 warp-out 分流、WS 心跳与菜单 hook。
EOF
            ;;
        vendor)
            cat <<EOF
xray-warp vendor <status|check>
  status  显示两份上游快照的位置与版本：
            vendor/233boy-xray         （233boy/Xray release，GPL-3.0）
            vendor/cateacc-warp-unlock （CatEacc warp-unlock.sh，MIT）
  check   用同目录 SHA256SUMS 校验快照完整性，并显示当前已安装的 233boy 脚本版本
  查找顺序：XRAY_WARP_VENDOR_DIR / XRAY_WARP_CATEACC_DIR → 脚本所在仓库的 vendor/
EOF
            ;;
        sync)
            cat <<EOF
xray-warp sync [--only all|233boy|cateacc] [--dest 仓库目录] [--dry-run]
  维护者命令：把上游最新内容重新抓回“仓库副本”的 vendor/ 目录，并刷新 VERSION 与 SHA256SUMS，
  便于在 233boy/CatEacc 仍在维护时同步跟进；在 git 仓库内会顺带列出变更文件（不会自动提交）。
  --dry-run 只比较哈希不写文件；--dest 指定仓库路径（默认从 XRAY_WARP_REPO_DIR、脚本目录、当前目录里找 vendor/）
EOF
            ;;
        update)
            cat <<EOF
xray-warp update [core|sh|dat] [版本]
  先执行 233boy 自身的 xray update（换核心 / 换脚本 / 换 geo 数据），随后自动 repair 补回适配。
  update sh 会覆盖 ${XRAY_SH_DIR}，菜单 hook 由 repair 重新注入；update dat 后 repair 会把分流规则
  升级到完整 geosite 级别（如果新 geosite.dat 含 google-gemini）。
EOF
            ;;
        x)
            printf '%s\n' "xray-warp x <233boy 参数...>：透传给 233boy 管理脚本（${XRAY_MGR_BIN}）。" \
                "例如 xray-warp x status / x log / x url 名称 / x info 名称 / x bin version。"
            ;;
        restart)
            printf '%s\n' "xray-warp restart [all|xray|warp]：重启 Xray（带 active 检查）与/或 cateacc-warp；warp 会等待端口就绪。"
            ;;
        patch | unpatch)
            cat <<EOF
xray-warp ${topic} [--no-restart]
  patch   生成含 warp-out 出站与两条规则（QUIC 屏蔽 + Google/Gemini 走 warp-out）的配置，
          写临时 .json 跑 xray run -test，按 geosite:google-gemini → geosite:google → 纯显式域名自动降级；
          与现有配置语义一致时跳过写入。
  unpatch 只移除本工具加的 warp-out 出站与带 domain:gemini.google.com 标记的 udp/443 规则。
EOF
            ;;
        ws-heartbeat)
            cat <<EOF
xray-warp ws-heartbeat [秒，默认 ${WARP_WS_HEARTBEAT}]
  只改含 ws 传输的入站文件：streamSettings.wsSettings.heartbeatPeriod=秒（Cloudflare 对空闲 WebSocket 约 100 秒断连，
  Xray 入站侧 hub.go 会按该值发 ping 帧），并把 sniffing.destOverride 补上 quic。
  逐个备份、语义比较跳过已合规文件、xray run -test 失败自动还原、成功后重启 xray。
EOF
            ;;
        strategy)
            printf '%s\n' "xray-warp strategy <ipv4|ipv6|auto>：改写 wireproxy.conf 的 [Resolve] ResolveStrategy 并重启 WARP。" \
                "默认/推荐 ipv4：wireproxy v1.1.x 在双栈下 auto 会优先 IPv6，导致 Gemini 会话出现两个出口 IP 被判定异常流量。"
            ;;
        integrate | unintegrate)
            cat <<EOF
xray-warp ${topic}
  integrate   向 ${XRAY_SH_DIR}/src/core.sh 注入 __xray_warp_cli 钩子、mainmenu 第 11 项「WARP 解锁分流」、
              is_main_menu 的 11) 分支、main() 的 warp|w 分派，并给 help.sh 加帮助行 → 直接运行 xray 即可看到第 11 项。
  unintegrate 精确移除以上注入（可还原为与上游逐字节一致）。
  两者都先备份、bash -n 校验，失败即放弃；重复执行不会叠加。
EOF
            ;;
        status | verify)
            cat <<EOF
xray-warp ${topic}
  status  汇总：WARP 服务与出口家族、ResolveStrategy、Xray 补丁就位情况、所用 geosite 分类、
          WS 心跳数量、菜单 hook、guard 状态、内置快照位置、xray core 与 233boy 脚本版本
  verify  自检：连续 3 次 WARP 出口（应为同一 IPv4）、wireproxy.conf 关键行、ss 监听端口、
          xray run -test、access.log 中 ">> warp-out" 记录，并给出仍失败时的排查顺序（含客户端 CF 优选 IP）
EOF
            ;;
        warp-install)
            printf '%s\n' "xray-warp warp-install：只做本项目改写版的 WARP 安装（wireproxy+wgcf+systemd+ResolveStrategy=ipv4），不动 Xray 配置。"
            ;;
        warp-upstream)
            cat <<EOF
xray-warp warp-upstream <enable|status|uninstall|-h>
  直通运行内置的 CatEacc 原版 warp-unlock.sh（MIT），保持与上游用法一致，用于比对或临时救急。
  注意：上游 enable 会重写 wireproxy.conf 且不写 [Resolve] ResolveStrategy，
  执行完请跑 sudo xray-warp repair 补回 ipv4 与其他适配。
EOF
            ;;
        profile)
            cat <<EOF
xray-warp profile [show | set <gemini|ai|streaming|all>]
  gemini     最小改动。Google 全生态（登录/静态资源/API）+ Gemini 专用域名
  ai         gemini + OpenAI/ChatGPT（geosite:openai + openai.com/chatgpt.com/oaistatic.com/oaiusercontent.com）
             + Anthropic/Claude（geosite:anthropic + anthropic.com/claude.ai/claude.com）
  streaming  Netflix（geosite:netflix + netflix.com/nflxvideo.net/nflximg.net/...）
             + Disney+（geosite:disney + disneyplus.com/bamgrid.com/dssott.com/...）
             + Spotify（geosite:spotify + spotify.com/scdn.co/spotifycdn.com/...）
  all        以上全部（= AI + 流媒体）
  交互选择: xray-warp profile choose（install 首次运行也会询问，回车默认 ai）
  持久化: 写入 ${WARP_PROFILE_FILE}；set/choose 后立即重算 Xray 规则（xray -test 通过才写入并重启）。
  临时覆盖: WARP_UNLOCK_PROFILE=ai sudo -E xray-warp repair
  说明: 规则仍然按 geosite 可用性自动降级（缺 google-gemini → 去它；缺更多 → 只用显式域名）。
        被送入 warp-out 的服务与 Gemini 共享同一 WARP 出口；同一会话内不要混用直连与 WARP。
EOF
            ;;
        uninstall)
            printf '%s\n' "xray-warp uninstall [--purge] [--yes]：关闭并删除 guard 单元 → unpatch Xray 分流 → 停掉并删除 cateacc-warp 服务与 ${WARP_DIR}（--purge 连带删除 /usr/local/bin/wireproxy 与 wgcf）。"
            ;;
        env)
            cat <<EOF
可覆盖的环境变量：
  WARP_DIR=${WARP_DIR}                     WP_BIN=${WP_BIN}
  WGCF_BIN=${WGCF_BIN}                     WARP_SERVICE=${WARP_SERVICE}
  WARP_PORT=${SOCKS_PORT}                      WARP_RESOLVE_STRATEGY=${WARP_RESOLVE_STRATEGY}
  WARP_WS_HEARTBEAT=${WARP_WS_HEARTBEAT}                     WARP_FORCE_V4ONLY=${WARP_FORCE_V4ONLY}
  XRAY_CONF=${XRAY_CONF}
  XRAY_CONF_DIR=${XRAY_CONF_DIR}               XRAY_SH_DIR=${XRAY_SH_DIR}
  XRAY_BIN（留空自动探测）            XRAY_MGR_BIN=${XRAY_MGR_BIN}
  XRAY_WARP_BIN=${XRAY_WARP_BIN}
  XRAY_WARP_VENDOR_DIR=${XRAY_WARP_VENDOR_DIR}
  XRAY_WARP_CATEACC_DIR=${XRAY_WARP_CATEACC_DIR}
  GUARD_PATH_UNIT / GUARD_SVC_UNIT / XRAY_WARP_REPO_DIR / ALLOW_NON_ROOT / SKIP_TEST
EOF
            ;;
        files)
            cat <<EOF
本工具会写入/修改的文件：
  ${XRAY_CONF}                       warp-out 出站 + 2 条规则（写前备份）
  ${XRAY_CONF_DIR}/*.json     仅含 ws 入站的文件加 heartbeatPeriod / quic（写前备份）
  ${WARP_DIR}/wireproxy.conf        WARP WireProxy 配置（含 [Resolve]）
  ${WARP_SERVICE_FILE}
  /etc/systemd/system/xray-warp-guard.{path,service}
  ${XRAY_SH_DIR}/src/{core.sh,help.sh}  菜单 hook（写前备份）
  ${XRAY_SH_DIR}                    仅 upgrade-sh 时替换（先整目录备份）
只读使用：/etc/xray/bin/xray（-test / version）、/var/log/xray/access.log
EOF
            ;;
        compat)
            cat <<EOF
兼容与独立性说明：
  - 不依赖上游仓库在线：WARP 安装逻辑已在本脚本内实现（改编自 CatEacc warp-unlock.sh，MIT），
    233boy 管理脚本另有内置快照 vendor/233boy-xray（GPL-3.0），upgrade-sh --vendored 即可离线安装。
  - 仍可跟进上游：默认 upgrade-sh 取 233boy 最新 release；sync 可刷新仓库里的两份快照。
  - 与上游脚本共存：xray up / xray fix / xray change / xray update sh 之后由 repair（或 guard 自动）补回适配，
    不修改 233boy 的模板逻辑，也不接管它的日常命令（xray-warp x <参数> 可透传）。
  - 许可证：项目整体 GPL-3.0（适配 GPL-3.0 的 233boy 脚本）；WARP 段源自 MIT 的 CatEacc 脚本，
    原文见 LICENSE.MIT，逐文件对照见 NOTICE。
EOF
            ;;
        menu)
            printf '%s\n' "xray-warp menu：交互菜单（直接运行 xray-warp 即是），适合在 233boy 菜单第 11 项里使用。"
            ;;
        *)
            die "没有该帮助主题: $topic（可用主题: ${HELP_TOPICS}；xray-warp help 看总览）"
            ;;
    esac
}

cmd_install_full() {
    need_root
    if [ -n "$WARP_PROFILE_REQ" ]; then
        case "$WARP_PROFILE_REQ" in gemini | ai | streaming | all) profile_write "$WARP_PROFILE_REQ" ;; *) die "--profile 只能是 gemini|ai|streaming|all" ;; esac
        log "指定分流档位: ${WARP_PROFILE_REQ}（$(xray_profile_desc "$WARP_PROFILE_REQ")）"
    fi
    warp_install_core
    if [ "$DO_XRAY_PATCH" = 1 ] && [ -f "$XRAY_CONF" ] && [ -z "$WARP_PROFILE_REQ" ] && [ ! -f "$WARP_PROFILE_FILE" ]; then
        log "首次安装：选择要解锁的服务（只写档位，稍后由 repair 一次性应用）"
        profile_choose defer || true
    fi
    if [ "$DO_XRAY_PATCH" = 1 ]; then
        if [ -f "$XRAY_CONF" ]; then
            log "应用 Xray 侧适配（分流规则 / WS 心跳 / 233boy 菜单 hook）..."
            if [ "$DO_RESTART" = 1 ]; then cmd_repair; else cmd_repair --no-restart; fi
        else
            warn "未找到 $XRAY_CONF，跳过 Xray 侧适配（装好 233boy/Xray 后执行: sudo xray-warp repair）"
        fi
    else
        log "已指定 --no-xray，跳过 Xray 侧适配（稍后可执行: sudo xray-warp repair）"
    fi
    if [ "$DO_GUARD" = 1 ] && [ -f "$XRAY_CONF" ]; then
        cmd_guard enable
    fi
    echo
    ok "安装完成。WARP + Xray 分流 + WS 心跳 + 233boy 菜单已同步适配。"
    if find_vendor_dir; then
        log "内置上游快照: ${VENDOR_DIR}（$(vendor_version)）→ 上游失效时用 sudo xray-warp upgrade-sh --vendored"
    else
        warn "未找到内置 233boy 脚本快照（install.sh 会装到 ${XRAY_WARP_VENDOR_DIR}；也可直接在仓库目录里运行本脚本）"
    fi
    log "接着在客户端用无痕窗口测试 Gemini；或运行 sudo xray-warp verify"
}

cmd_uninstall_full() {
    need_root
    if [ "$ASSUME_YES" != 1 ]; then
        local ans=""
        read -rp " 将关闭守护、撤销 Xray 分流补丁并卸载 WARP 服务，确认? [y/N] " ans || true
        [[ "$ans" =~ ^[Yy]$ ]] || { log "已取消"; return 0; }
    fi
    cmd_guard disable 2>/dev/null || true
    if [ -f "$XRAY_CONF" ]; then
        cmd_xray_unpatch || warn "撤销 Xray 补丁失败，继续卸载 WARP"
    fi
    cmd_warp_uninstall
}

cmd_menu() {
    local pick s
    while :; do
        echo
        printf ' %s--------- xray-warp-sh v%s (233boy/Xray 适配) ---------%s\n' "$C_C" "$SCRIPT_VERSION" "$C_R"
        echo "  1) 一键安装 WARP + 同步适配 Xray（分流/WS 心跳/菜单）+ 开启守护"
        echo "  2) 只安装/修复 WARP 服务"
        echo "  3) 查看状态（WARP / Xray / WS 心跳 / 守护 / 快照）"
        echo "  4) 端到端自检"
        echo "  5) 一键修复全部适配（repair；233boy 升级或改配置后适配丢失时用）"
        echo "  6) 仅重新应用 Xray 分流补丁"
        echo "  7) 仅撤销 Xray 分流补丁"
        echo "  8) 给 WS 入站加心跳（CF 橙云长连接适配，默认 ${WARP_WS_HEARTBEAT}s）"
        echo "  9) 把 WARP 选项接入 233boy 管理菜单"
        echo " 10) 撤销 233boy 菜单接入"
        echo " 11) 切换 WARP 解析策略（默认 ipv4）"
        echo " 12) 开启自动守护（233boy 升级/改配置后自动 repair）"
        echo " 13) 关闭自动守护 / 查看守护状态"
        echo " 14) 升级/恢复 233boy 管理脚本（默认上游最新，失败自动用内置快照）"
        echo " 15) 查看/校验内置上游快照（233boy + CatEacc warp-unlock）"
        echo " 16) 透传 233boy xray 命令（status / update core / update dat / log ...）"
        echo " 17) 重启服务（xray / warp / 全部）"
        echo " 18) 直通运行上游 CatEacc warp-unlock.sh（enable/status/uninstall）"
        echo " 19) 卸载（关闭守护 + 撤销 Xray 补丁 + 卸载 WARP）"
        echo " 20) 切换分流档位（gemini / ai / streaming / all）"
        echo "  0) 退出"
        read -rp " 请选择: " pick || return 0
        case "$pick" in
            1) cmd_install_full ;;
            2) warp_install_core ;;
            3) cmd_status ;;
            4) cmd_verify ;;
            5) cmd_repair ;;
            6) cmd_xray_patch ;;
            7) cmd_xray_unpatch ;;
            8) read -rp " 心跳秒数 [默认 ${WARP_WS_HEARTBEAT}]: " s || true; cmd_ws_heartbeat "${s:-$WARP_WS_HEARTBEAT}" ;;
            9) cmd_integrate ;;
            10) cmd_unintegrate ;;
            11) read -rp " 策略 [ipv4/ipv6/auto，默认 ipv4]: " s || true; cmd_strategy "${s:-ipv4}" ;;
            12) cmd_guard enable ;;
            13) cmd_guard status ;;
            14) read -rp " 来源 [enter=上游优先 / v=内置快照]: " s || true; if [[ "$s" =~ ^[Vv]$ ]]; then cmd_upgrade_sh --vendored; else cmd_upgrade_sh; fi ;;
            15) cmd_vendor status; cmd_vendor check ;;
            16) read -rp " 输入 233boy xray 命令（如 status、update core、update dat）: " s || true; if [ -n "$s" ]; then cmd_xray_passthrough $s; fi ;;
            17) read -rp " 重启 [all/xray/warp，默认 all]: " s || true; cmd_restart "${s:-all}" ;;
            18) read -rp " 上游 warp-unlock.sh 子命令 [enable/status/uninstall，默认 status]: " s || true; cmd_warp_upstream "${s:-status}" ;;
            19) cmd_uninstall_full ;;
            20) profile_choose ;;
            0 | "") return 0 ;;
            *) warn "无效选项: $pick" ;;
        esac
        echo
        read -rp " 按回车返回菜单..." _ || true
    done
}

main() {
    local cmd="${1:-menu}"
    [ $# -gt 0 ] && shift
    case "$cmd" in
        x | xray | 233) : ;;
        *) case "${1:-}" in -h | --help) cmd_help "$cmd"; return 0 ;; esac ;;
    esac
    case "$cmd" in
        install | enable)
            while [ $# -gt 0 ]; do
                case "$1" in
                    --no-xray) DO_XRAY_PATCH=0 ;;
                    --no-restart) DO_RESTART=0 ;;
                    --no-guard) DO_GUARD=0 ;;
                    --profile) shift; WARP_PROFILE_REQ="${1:-}" ;;
                    *) die "未知选项: $1" ;;
                esac
                shift
            done
            cmd_install_full
            ;;
        warp-install) warp_install_core ;;
        repair) cmd_repair "$@" ;;
        guard) cmd_guard "${1:-status}" ;;
        upgrade-sh | upgrade-233boy | upgrade233) cmd_upgrade_sh "$@" ;;
        update | up) cmd_update "$@" ;;
        restart) cmd_restart "${1:-all}" ;;
        x | xray | 233) cmd_xray_passthrough "$@" ;;
        patch)
            while [ $# -gt 0 ]; do
                case "$1" in --no-restart) DO_RESTART=0 ;; *) die "未知选项: $1" ;; esac
                shift
            done
            cmd_xray_patch
            ;;
        unpatch)
            while [ $# -gt 0 ]; do
                case "$1" in --no-restart) DO_RESTART=0 ;; *) die "未知选项: $1" ;; esac
                shift
            done
            cmd_xray_unpatch
            ;;
        ws-heartbeat) cmd_ws_heartbeat "${1:-$WARP_WS_HEARTBEAT}" ;;
        strategy) cmd_strategy "${1:-}" ;;
        profile) cmd_profile "${1:-show}" "${2:-}" ;;
        integrate) cmd_integrate ;;
        unintegrate) cmd_unintegrate ;;
        status) cmd_status ;;
        verify) cmd_verify ;;
        uninstall)
            while [ $# -gt 0 ]; do
                case "$1" in
                    --purge) PURGE=1 ;;
                    --yes | -y) ASSUME_YES=1 ;;
                    *) die "未知选项: $1" ;;
                esac
                shift
            done
            cmd_uninstall_full
            ;;
        menu) cmd_menu ;;
        version | -v | --version) echo "xray-warp-sh v${SCRIPT_VERSION}" ;;
        help | -h | --help) cmd_help "${1:-}" ;;
        sync | sync-upstream) cmd_sync "$@" ;;
        vendor) cmd_vendor "${1:-status}" ;;
        warp-upstream | upstream-warp) cmd_warp_upstream "$@" ;;
        *) err "未知命令: $cmd"; log "查看帮助: xray-warp help 或 xray-warp help <命令>"; cmd_help; exit 2 ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
