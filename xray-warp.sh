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

SCRIPT_VERSION="1.1.0"

# ---------- 可覆盖的默认值 ----------
WARP_DIR="${WARP_DIR:-/etc/cateacc-warp}"                 # 与上游 warp-unlock.sh 一致，便于接管旧安装
WP_BIN="${WP_BIN:-/usr/local/bin/wireproxy}"
WGCF_BIN="${WGCF_BIN:-/usr/local/bin/wgcf}"
WARP_SERVICE="${WARP_SERVICE:-cateacc-warp}"
WARP_SERVICE_FILE="${WARP_SERVICE_FILE:-/etc/systemd/system/${WARP_SERVICE}.service}"
SOCKS_PORT="${WARP_PORT:-40000}"
WARP_TAG="${WARP_TAG:-warp-out}"
WARP_RESOLVE_STRATEGY="${WARP_RESOLVE_STRATEGY:-ipv4}"    # ipv4 | ipv6 | auto
WARP_FORCE_V4ONLY="${WARP_FORCE_V4ONLY:-0}"               # 1 = 连隧道地址也去掉 IPv6
WARP_WS_HEARTBEAT="${WARP_WS_HEARTBEAT:-30}"              # WS 入站 heartbeatPeriod（秒）

XRAY_CONF="${XRAY_CONF:-/etc/xray/config.json}"
XRAY_CONF_DIR="${XRAY_CONF_DIR:-/etc/xray/conf}"
XRAY_BIN="${XRAY_BIN:-}"
XRAY_SH_DIR="${XRAY_SH_DIR:-/etc/xray/sh}"
XRAY_MGR_BIN="${XRAY_MGR_BIN:-/usr/local/bin/xray}"
XRAY_WARP_BIN="${XRAY_WARP_BIN:-/usr/local/bin/xray-warp}"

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

XRAY_EXPLICIT_DOMAINS=(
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

# level: 0=geosite:google-gemini + geosite:google + 显式; 1=去掉 google-gemini; 2=去掉全部 geosite（仅显式域名）
xray_domains_json() {
    local level="${1:-0}"
    local -a all=()
    if [ "$level" -eq 0 ]; then all+=("geosite:google-gemini"); fi
    if [ "$level" -le 1 ]; then all+=("geosite:google"); fi
    all+=("${XRAY_EXPLICIT_DOMAINS[@]}")
    jq -cn --args '$ARGS.positional' "${all[@]}"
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
        domains=$(xray_domains_json "$level") || return 1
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
        warn "已降级为仅显式域名（未使用 geosite:google-gemini / geosite:google）。可执行 xray update dat 更新 geosite 后重跑本命令"
    elif [ "$level" -eq 1 ]; then
        warn "geosite:google-gemini 不可用，已降级为 geosite:google + 显式域名"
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

# 就地升级 233boy/Xray 管理脚本：只替换 /etc/xray/sh（脚本目录），不碰
#   /etc/xray/config.json、/etc/xray/conf、/etc/xray/bin、systemd unit、Caddy、证书
cmd_upgrade_sh() {
    need_root
    need_cmd curl
    [ -d "$XRAY_SH_DIR" ] || die "找不到 233boy 脚本目录 $XRAY_SH_DIR（请先安装 233boy/Xray）"
    local tag=""
    if [ "${1:-}" = "--tag" ]; then tag="${2:-}"; elif [ $# -gt 0 ] && [[ "$1" != -* ]]; then tag="$1"; fi
    if [ -z "$tag" ]; then
        tag=$(github_latest_tag "https://api.github.com/repos/233boy/Xray/releases/latest" || true)
    fi
    [ -n "$tag" ] || die "获取 233boy/Xray 最新版本失败；可手动指定: xray-warp upgrade-sh v1.37"
    local tmp; tmp=$(mktemp -d) || die "mktemp 失败"
    local url="https://github.com/233boy/Xray/releases/download/${tag}/code.zip"
    log "下载 233boy/Xray 管理脚本 ${tag} ..."
    if ! curl -fsSL --connect-timeout 10 --max-time 120 -o "$tmp/code.zip" "$url"; then
        rm -rf "$tmp"; die "下载失败: $url"
    fi
    mkdir -p "$tmp/extract"
    if command -v unzip >/dev/null 2>&1; then
        unzip -qo "$tmp/code.zip" -d "$tmp/extract" || { rm -rf "$tmp"; die "解压 code.zip 失败"; }
    elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import zipfile, sys; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' \
            "$tmp/code.zip" "$tmp/extract" || { rm -rf "$tmp"; die "解压 code.zip 失败"; }
    else
        rm -rf "$tmp"; die "缺少 unzip（或 python3）"
    fi
    local root="$tmp/extract"
    if [ ! -f "$root/src/core.sh" ]; then
        local cand
        cand=$(find "$root" -maxdepth 3 -path '*/src/core.sh' -print -quit 2>/dev/null || true)
        if [ -n "$cand" ]; then root=$(dirname "$(dirname "$cand")"); fi
    fi
    [ -f "$root/src/core.sh" ] && [ -f "$root/src/init.sh" ] || { rm -rf "$tmp"; die "code.zip 结构不符合预期（找不到 src/core.sh）"; }
    local f
    for f in "$root"/*.sh "$root"/src/*.sh; do
        [ -f "$f" ] || continue
        bash -n "$f" || { rm -rf "$tmp"; die "新脚本语法校验失败: $f"; }
    done
    local bak="${XRAY_SH_DIR}.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "$XRAY_SH_DIR" "$bak" || { rm -rf "$tmp"; die "备份 ${XRAY_SH_DIR} 失败"; }
    # 基线：旧脚本在当前环境能否正常运行 version（若旧脚本本身跑不起来，就不拿运行校验卡新脚本）
    local base_ok=1
    "$XRAY_SH_DIR/xray.sh" version >/dev/null 2>&1 || base_ok=0
    # 只替换脚本目录内容；服务端配置、核心、证书、Caddy、systemd unit 一律不动
    rm -rf "$XRAY_SH_DIR/src"
    local rel
    ( cd "$root" && find . -type f -print ) | while IFS= read -r rel; do
        rel="${rel#./}"
        mkdir -p "$XRAY_SH_DIR/$(dirname "$rel")"
        cp -a "$root/$rel" "$XRAY_SH_DIR/$rel" || exit 1
    done
    chmod +x "$XRAY_SH_DIR/xray.sh" "$XRAY_SH_DIR/install.sh" 2>/dev/null || true
    if [ ! -e "$XRAY_MGR_BIN" ] && [ ! -L "$XRAY_MGR_BIN" ]; then
        mkdir -p "$(dirname "$XRAY_MGR_BIN")" 2>/dev/null || true
        ln -sf "$XRAY_SH_DIR/xray.sh" "$XRAY_MGR_BIN"
    fi
    local okv=1
    if ! bash -n "$XRAY_SH_DIR/xray.sh" || ! bash -n "$XRAY_SH_DIR/src/core.sh"; then okv=0; fi
    if [ "$okv" = 1 ] && [ "$base_ok" = 1 ] && ! "$XRAY_SH_DIR/xray.sh" version >/dev/null 2>&1; then okv=0; fi
    if [ "$okv" != 1 ]; then
        rm -rf "$XRAY_SH_DIR"; cp -a "$bak" "$XRAY_SH_DIR"
        rm -rf "$tmp"
        die "新脚本未通过运行校验，已回滚 ${XRAY_SH_DIR}（备份保留: $bak）"
    fi
    rm -rf "$tmp"
    ok "233boy/Xray 管理脚本已升级到 ${tag}（旧脚本备份: $bak）"
    log "配置/核心/Caddy/证书均未改动；正在重新注入 xray-warp 适配..."
    QUIET=0
    cmd_repair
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

cmd_help() {
    cat <<EOF
xray-warp-sh v${SCRIPT_VERSION} — 233boy/Xray 的 Cloudflare WARP 解锁分流扩展

用法: xray-warp <命令> [选项]

  install [--no-xray] [--no-restart] [--no-guard]
                                       一键：安装 WARP + 自动修复全部适配（分流/WS心跳/菜单）+ 开启守护
  warp-install                         只安装/修复 WARP 服务（不动 Xray）
  repair [--quiet] [--dry-run] [--no-restart] [--force]
                                       一键补回所有适配：wireproxy ipv4、warp-out 分流规则、WS 心跳、233boy 菜单 hook
                                       （幂等：只在确有变化时写文件/重启；233boy 升级/改配置后跑它即可）
  guard <enable|disable|status>        自动守护：systemd path 监听 xray 配置/脚本/wireproxy，变化后自动 repair
  upgrade-sh [标签]                    就地升级 233boy/Xray 管理脚本到官方最新版（只换 /etc/xray/sh，不碰配置/核心/证书；完成后自动 repair）
  update [core|sh|dat]                 通过 233boy 更新 xray 核心/脚本/geo 数据，完成后自动 repair
  x <233boy 参数...>                   透传 233boy 管理脚本（如: xray-warp x status / xray-warp x log / xray-warp x url）
  restart [all|xray|warp]              重启 Xray / WARP
  patch [--no-restart]                 只给 /etc/xray/config.json 打 warp-out 出站与 Gemini 分流规则（已最新则跳过）
  unpatch [--no-restart]               撤销 Xray 分流补丁
  ws-heartbeat [秒]                    给 233boy 的 WS 入站加 wsSettings.heartbeatPeriod（默认 ${WARP_WS_HEARTBEAT}，适配 CF 橙云）
  strategy <ipv4|ipv6|auto>            修改 WARP 解析策略（默认 ipv4，修复双栈导致 Gemini IP≠IP）
  integrate | unintegrate              接入 / 撤销 233boy 管理菜单第 11 项「WARP 解锁分流」
  status                               查看 WARP、Xray、WS 心跳、菜单接入、守护状态
  verify                               端到端自检
  uninstall [--purge] [--yes]          卸载：撤销 Xray 补丁 + 卸载 WARP 服务与配置
  menu                                 交互菜单（直接运行 xray-warp 等同于此命令）
  version | help

环境变量: WARP_PORT=${SOCKS_PORT}  WARP_WS_HEARTBEAT=${WARP_WS_HEARTBEAT}  XRAY_CONF=${XRAY_CONF}  XRAY_CONF_DIR=${XRAY_CONF_DIR}  XRAY_BIN=${XRAY_BIN:-自动探测}  XRAY_SH_DIR=${XRAY_SH_DIR}
EOF
}

cmd_install_full() {
    need_root
    warp_install_core
    if [ "$DO_XRAY_PATCH" = 1 ]; then
        if [ -f "$XRAY_CONF" ]; then
            log "应用 Xray 侧适配（warp-out 分流规则 / WS 心跳 / 233boy 菜单 hook）..."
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
        echo "  3) 查看状态（WARP / Xray / WS 心跳 / 守护）"
        echo "  4) 端到端自检"
        echo "  5) 一键修复全部适配（repair，升级 233boy 或改配置后丢失适配时用）"
        echo "  6) 仅重新应用 Xray 分流补丁"
        echo "  7) 仅撤销 Xray 分流补丁"
        echo "  8) 给 WS 入站加心跳（CF 橙云长连接适配，默认 30s）"
        echo "  9) 把 WARP 选项接入 233boy 管理菜单"
        echo " 10) 撤销 233boy 菜单接入"
        echo " 11) 切换 WARP 解析策略（默认 ipv4）"
        echo " 12) 开启自动守护（233boy 升级/改配置后自动 repair）"
        echo " 13) 关闭自动守护 / 查看守护状态"
        echo " 14) 升级 233boy/Xray 管理脚本（保留服务端配置与核心，完成后自动 repair）"
        echo " 15) 透传 233boy xray 命令（如 status / update core / update dat / log）"
        echo " 16) 重启服务（xray / warp / 全部）"
        echo " 17) 卸载（关闭守护 + 撤销 Xray 补丁 + 卸载 WARP）"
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
            14) cmd_upgrade_sh ;;
            15) read -rp " 输入 233boy xray 命令（如 status、update core、update dat）: " s || true; if [ -n "$s" ]; then cmd_xray_passthrough $s; fi ;;
            16) read -rp " 重启 [all/xray/warp，默认 all]: " s || true; cmd_restart "${s:-all}" ;;
            17) cmd_uninstall_full ;;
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
        install | enable)
            while [ $# -gt 0 ]; do
                case "$1" in
                    --no-xray) DO_XRAY_PATCH=0 ;;
                    --no-restart) DO_RESTART=0 ;;
                    --no-guard) DO_GUARD=0 ;;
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
        help | -h | --help) cmd_help ;;
        *) cmd_help; exit 2 ;;
    esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
