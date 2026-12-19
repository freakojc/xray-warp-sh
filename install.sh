#!/usr/bin/env bash
# =============================================================================
# install.sh — 安装 xray-warp-sh（xray-warp.sh → /usr/local/bin/xray-warp）
# SPDX-License-Identifier: GPL-3.0-only
#
# 许可与来源：本项目适配 233boy/Xray（GPL-3.0），WARP 安装部分改编自
# CatEacc/vps-xray-runbook（MIT, Copyright (c) 2026 CatEacc）。
# 详见同目录 NOTICE、LICENSE、LICENSE.MIT。
# =============================================================================
set -euo pipefail

OWNER="${XRAY_WARP_OWNER:-freakojc}"
REPO="${XRAY_WARP_REPO:-xray-warp-sh}"
BRANCH="${XRAY_WARP_BRANCH:-main}"
RAW_BASE="${XRAY_WARP_RAW:-https://raw.githubusercontent.com/${OWNER}/${REPO}/${BRANCH}}"
TARGET="${TARGET:-/usr/local/bin/xray-warp}"
SRC_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 root 运行（sudo bash install.sh）" >&2
    exit 1
fi

if [ -f "${SRC_DIR}/xray-warp.sh" ]; then
    install -d -m 755 /usr/local/bin
    install -m 755 "${SRC_DIR}/xray-warp.sh" "$TARGET"
    echo "[OK] 已从本地目录安装: $TARGET"
elif command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 10 --max-time 120 "${RAW_BASE}/xray-warp.sh" -o "${TARGET}.new" \
        || { echo "从 ${RAW_BASE} 下载 xray-warp.sh 失败" >&2; exit 1; }
    install -m 755 "${TARGET}.new" "$TARGET"
    rm -f "${TARGET}.new"
    echo "[OK] 已从 ${RAW_BASE} 下载并安装: $TARGET"
else
    echo "未找到本地 xray-warp.sh，且缺少 curl" >&2
    exit 1
fi

bash -n "$TARGET" || { echo "脚本语法校验失败" >&2; exit 1; }
"$TARGET" version
echo
cat <<'EOF'
下一步（按顺序）:
  xray-warp install      # 一键：WARP + Xray 分流 + WS 心跳 + 233boy 菜单接入 + 自动守护
  xray-warp verify       # 端到端自检（出口应为唯一 IPv4、xray -test 应通过）

日常用法:
  xray-warp repair       # xray up / xray fix / xray change 之后补回适配（已开守护通常自动完成）
  xray-warp guard <enable|disable|status>   # 自动守护开关
  xray-warp upgrade-sh   # 只升级 233boy 管理脚本（不动服务端配置/核心/证书）
  xray-warp update [core|sh|dat] | x <233boy 参数> | restart
  xray-warp patch | unpatch | ws-heartbeat [秒] | strategy <ipv4|ipv6|auto>
  xray-warp status | verify | uninstall

适配前提: 已用 233boy/Xray 安装脚本（多配置布局: /etc/xray/config.json、/etc/xray/conf、/etc/xray/bin）。
EOF
