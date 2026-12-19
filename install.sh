#!/usr/bin/env bash
# =============================================================================
# install.sh — 安装 xray-warp-sh
#   * xray-warp.sh        → /usr/local/bin/xray-warp
#   * vendor/233boy-xray  → /usr/local/share/xray-warp-sh/vendor/233boy-xray
#   * vendor/cateacc-warp-unlock → /usr/local/share/xray-warp-sh/vendor/cateacc-warp-unlock
# SPDX-License-Identifier: GPL-3.0-only
#
# 许可与来源：本项目适配 233boy/Xray（GPL-3.0，vendor 快照保留其上游 LICENSE）；
# WARP 逻辑改编自 CatEacc/vps-xray-runbook（MIT, Copyright (c) 2026 CatEacc，
# 原文见 LICENSE.MIT 与 vendor/cateacc-warp-unlock/LICENSE）。详见 NOTICE。
# =============================================================================
set -euo pipefail

OWNER="${XRAY_WARP_OWNER:-freakojc}"
REPO="${XRAY_WARP_REPO:-xray-warp-sh}"
BRANCH="${XRAY_WARP_BRANCH:-main}"
RAW_BASE="${XRAY_WARP_RAW:-https://raw.githubusercontent.com/${OWNER}/${REPO}/${BRANCH}}"
TARBALL="${XRAY_WARP_TARBALL:-https://codeload.github.com/${OWNER}/${REPO}/tar.gz/refs/heads/${BRANCH}}"
TARGET="${TARGET:-/usr/local/bin/xray-warp}"
SHARE_DIR="${SHARE_DIR:-/usr/local/share/xray-warp-sh}"
SRC_DIR="$(cd "$(dirname "$0")" 2>/dev/null && pwd || pwd)"
WORK=""

cleanup() { [ -n "$WORK" ] && rm -rf "$WORK"; }
trap cleanup EXIT

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 root 运行（sudo bash install.sh）" >&2
    exit 1
fi
command -v curl >/dev/null 2>&1 || { echo "缺少 curl" >&2; exit 1; }

install_xray_warp() { # $1 = 含 xray-warp.sh 的目录
    if [ -f "$1/xray-warp.sh" ]; then
        install -d -m 755 /usr/local/bin
        install -m 755 "$1/xray-warp.sh" "$TARGET"
        echo "[OK] 已安装: $TARGET"
    else
        curl -fsSL --connect-timeout 10 --max-time 120 "$RAW_BASE/xray-warp.sh" -o "${TARGET}.new"
        install -m 755 "${TARGET}.new" "$TARGET"
        rm -f "${TARGET}.new"
        echo "[OK] 已从 ${RAW_BASE} 下载并安装: $TARGET"
    fi
}

install_vendor() { # $1 = 含 vendor/ 的目录
    local src="$1/vendor" name=0
    [ -d "$src" ] || return 0
    install -d -m 755 "$SHARE_DIR/vendor"
    for name in 233boy-xray cateacc-warp-unlock; do
        if [ -d "$src/$name" ]; then
            rm -rf "$SHARE_DIR/vendor/$name"
            cp -a "$src/$name" "$SHARE_DIR/vendor/$name"
            echo "[OK] 已安装上游快照: $SHARE_DIR/vendor/$name"
        fi
    done
}

if [ -f "${SRC_DIR}/xray-warp.sh" ] && [ -d "${SRC_DIR}/vendor" ]; then
    echo "[i] 使用本地仓库目录安装: $SRC_DIR"
    install_xray_warp "$SRC_DIR"
    install_vendor "$SRC_DIR"
else
    # curl | bash 的情况：拉仓库 tarball，一并取 xray-warp.sh 与 vendor/
    WORK="$(mktemp -d)"
    if curl -fsSL --connect-timeout 10 --max-time 180 "$TARBALL" -o "$WORK/repo.tar.gz" 2>/dev/null \
        && tar -xzf "$WORK/repo.tar.gz" -C "$WORK" 2>/dev/null; then
        ROOT="$(find "$WORK" -maxdepth 1 -mindepth 1 -type d | head -n 1)"
        [ -n "$ROOT" ] && [ -f "$ROOT/xray-warp.sh" ] || ROOT=""
    fi
    if [ -n "$ROOT" ]; then
        echo "[i] 已从仓库 tarball 安装（含 vendor 快照）"
        install_xray_warp "$ROOT"
        install_vendor "$ROOT"
    else
        echo "[!] 未取得仓库 tarball，仅下载单文件 xray-warp.sh；上游快照需之后用 git clone + install.sh 补装" >&2
        install_xray_warp "$SRC_DIR"
    fi
fi

bash -n "$TARGET" || { echo "脚本语法校验失败" >&2; exit 1; }
"$TARGET" version
echo
"$TARGET" vendor status 2>/dev/null | sed 's/^/  /' || true
echo
cat <<'EOF'
下一步（按顺序）:
  xray-warp install      # 一键：WARP + Xray 分流 + WS 心跳 + 233boy 菜单接入 + 自动守护
  xray-warp verify       # 端到端自检（出口应为唯一 IPv4、xray -test 应通过）

日常用法:
  xray-warp repair       # xray up / xray fix / xray change 之后补回适配（已开守护通常自动）
  xray-warp guard <enable|disable|status>
  xray-warp upgrade-sh   # 升级/恢复 233boy 管理脚本：默认上游最新，--vendored 用内置快照（离线）
  xray-warp vendor <status|check>          # 查看/校验两份上游快照
  xray-warp sync --dry-run                 # 维护者：把上游最新重新抓进仓库 vendor/
  xray-warp update [core|sh|dat] | x <233boy 参数> | restart | patch | unpatch
  xray-warp help [命令]                    # 详细帮助（含 env / files / compat 主题）

适配前提: 已用 233boy/Xray 安装脚本（/etc/xray/config.json、/etc/xray/conf、/etc/xray/bin）。
EOF
