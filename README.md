# xray-warp-sh

给 [233boy/Xray](https://github.com/233boy/Xray) 一键脚本（多配置布局）加一个 **Cloudflare WARP 解锁分流** 的独立选项：一条命令装好 WARP（WireProxy 本机 SOCKS5 `127.0.0.1:40000`），并把 Gemini / Google 相关流量在 Xray 服务端分流到 WARP 出口。WARP 安装部分合并自 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh`，并按实际调测结果做了适配和修复。

> 本项目不是 233boy/Xray 的完整分支，而是在其脚本和配置结构上做 WARP 适配的附加工具。

## 特性

- **一键安装**：自动装 `wireproxy`（最新 v1.1.x）+ `wgcf`，注册免费 WARP，生成 systemd 服务 `cateacc-warp.service`，复用同名服务与 `/etc/cateacc-warp` 目录（接管已有安装）。
- **修复 Gemini「异常流量 IP A ≠ IP B」**：wireproxy 配置默认写入 `[Resolve] ResolveStrategy = ipv4`，锁死 WARP 出口为单一 IPv4（详见下方调测结论）。
- **适配 233boy 配置结构**：只改 `/etc/xray/config.json`——追加 `warp-out` 出站（`direct` 保持第一位默认出站），在 `api` 规则之后、`geoip:cn` 等规则之前插入两条规则；`/etc/xray/conf/*.json` 三个入站共用，无需逐个修改。幂等、自动备份。
- **安全校验与回滚**：写入前用真实 `/etc/xray/bin/xray run -test -config ... -confdir ...` 校验；不通过不改原配置；重启后非 active 自动回滚。
- **geosite 自动降级**：`geosite:google-gemini` 缺失（旧 geosite.dat）时自动降到 `geosite:google + 显式域名`，再不行降到纯显式域名列表，不会因分类缺失把 Xray 配置写坏。
- **WS 心跳适配**：`ws-heartbeat` 给经 Cloudflare 橙云的 WS 入站加 `wsSettings.heartbeatPeriod`（默认 30s）并补齐嗅探 `quic`。
- **接入 233boy 菜单**：`integrate` 在主菜单追加第 11 项「WARP 解锁分流 (xray-warp-sh)」，并支持 `xray warp ...` 命令；`unintegrate` 可精确还原，改前备份、`bash -n` 校验失败自动放弃。
- **端到端自检**：`verify` 检查 WARP 出口是否唯一 IPv4、服务是否监听、`xray -test`、规则是否就位、最近命中 `warp-out` 的访问日志。

## 快速开始

前提：已用 233boy/Xray 安装脚本装好 Xray（存在 `/etc/xray/config.json`、`/etc/xray/conf/`、`/etc/xray/bin/xray`），系统为 Ubuntu/Debian + systemd，有 `jq`、`curl`、`python3`。

```bash
# 1) 安装 xray-warp 到 /usr/local/bin/xray-warp
curl -fsSL https://raw.githubusercontent.com/freakojc/xray-warp-sh/main/install.sh | sudo bash
#    （也可以 git clone 后执行 sudo bash install.sh）

# 2) 一键：装 WARP + 打 Xray 分流补丁 + 校验 + 重启 xray
sudo xray-warp install

# 3) 把 WARP 选项接进 233boy 主菜单（之后直接运行 xray 选 11）
sudo xray-warp integrate

# 4) 自检
sudo xray-warp verify
```

然后在客户端用**无痕窗口**打开 `https://gemini.google.com` 登录测试；同一会话不要在两个不同节点之间来回切。

## 命令

| 命令 | 作用 |
|---|---|
| `xray-warp` / `xray-warp menu` | 交互菜单 |
| `xray-warp install [--no-xray] [--no-restart]` | 一键安装：WARP + Xray 分流补丁 + 重启 |
| `xray-warp warp-install` | 只安装/修复 WARP 服务（不动 Xray） |
| `xray-warp patch [--no-restart]` | 只给 Xray 打 `warp-out` 出站与 Gemini 分流规则（幂等） |
| `xray-warp unpatch [--no-restart]` | 撤销 Xray 分流补丁（还原到补丁前） |
| `xray-warp ws-heartbeat [秒]` | 给 WS 入站加心跳 `heartbeatPeriod`（默认 30）并补嗅探 `quic` |
| `xray-warp strategy <ipv4\|ipv6\|auto>` | 修改 WARP 的 `[Resolve] ResolveStrategy` 并重启（默认 `ipv4`） |
| `xray-warp integrate` / `unintegrate` | 接入 / 撤销 233boy 主菜单的「WARP 解锁分流」项与 `xray warp` 分发 |
| `xray-warp status` | 查看 WARP 出口、监听端口、Xray 补丁状态、菜单接入状态 |
| `xray-warp verify` | 端到端自检 |
| `xray-warp uninstall [--purge] [--yes]` | 撤销 Xray 补丁 + 卸载 WARP（`--purge` 同时删二进制） |

可用环境变量覆盖：`WARP_PORT`（默认 40000）、`WARP_DIR`、`WP_BIN`、`WGCF_BIN`、`WARP_SERVICE`、`XRAY_CONF`、`XRAY_CONF_DIR`、`XRAY_BIN`、`XRAY_SH_DIR`。

## 它对你的 Xray 配置做了什么

233boy/Xray 的 systemd 启动命令是：

```
/etc/xray/bin/xray run -config /etc/xray/config.json -confdir /etc/xray/conf
```

- `/etc/xray/config.json`：`log/dns/api/policy/routing/inbounds(api)/outbounds`，其中 `outbounds` 默认是 `[direct, block]`，规则顺序是 `api → bittorrent → geoip:cn → geosite:openai → geoip:private`。
- `/etc/xray/conf/*.json`：每个文件只含一个 `inbounds`，由 `-confdir` 追加合并。

`xray-warp patch` 在 `config.json` 中：

1. 追加出站（放末尾，`direct` 仍是第一位 = 默认出口）：

   ```json
   { "tag": "warp-out", "protocol": "socks",
     "settings": { "servers": [{ "address": "127.0.0.1", "port": 40000 }] } }
   ```

2. 在 `api` 规则之后插入（`block` 为该配置里的 blackhole tag，自动探测）：

   ```json
   { "type": "field", "domain": ["geosite:google-gemini", "geosite:google", "...显式域名..."],
     "network": "udp", "port": "443", "outboundTag": "block" }
   { "type": "field", "domain": ["geosite:google-gemini", "geosite:google", "...显式域名..."],
     "outboundTag": "warp-out" }
   ```

   第一条只对 Google/Gemini 域名屏蔽 UDP 443（QUIC），浏览器自动回退 TCP；第二条把 Gemini/AI Studio/API 及整个 Google 生态（登录、gstatic、apis 等）送进 `warp-out`，避免同一会话部分请求走 VPS 直连、部分走 WARP 引发其它风控。

3. 重复执行先移除旧规则再插入，不会叠加；`unpatch` 只移除本工具加的出站和规则。

## 调测结论（为什么默认值是这样）

1. **双栈 WARP 出口导致 Gemini「异常流量 IP A ≠ IP B」**  
   脚本从 `whyvl/wireproxy` 的最新 release 安装，实际拿到的是 `windtf/wireproxy` v1.1.x。其 `ResolveStrategy=auto` 的规则是：隧道接口同时有 IPv4 和 IPv6 地址时选 `ipv6` 优先——`gemini.google.com` 等有 AAAA 记录的域名走 WARP IPv6（`2a09:bac5:...`），只有 A 记录的走 WARP IPv4（`104.28.x.x`）。同一 Google 会话出现两个来源 IP，就触发该拦截页。  
   → 修复：`wireproxy.conf` 写入 `[Resolve]` `ResolveStrategy = ipv4`（`xray-warp strategy ipv4`）；`verify` 会连续 3 次检查出口是否稳定为 IPv4。旧版 wireproxy 不支持该字段，`xray-warp` 会自动升级到最新版。
2. **分流规则对所有入站生效**：XHTTP、WS、REALITY 三个入站共用 `config.json` 的 `outbounds/routing`，不存在“WS 没走 WARP”的配置差异；XHTTP 能用、WS 不能用时，先查出口栈是否唯一、再查链路与客户端。
3. **Cloudflare 橙云的 WS 长连接**：CF 对空闲 WebSocket 约 100 秒断开，而 Xray WS 默认不发 ping（`heartbeatPeriod` 默认 0）→ `ws-heartbeat` 设置 30s。
4. **客户端连接 Cloudflare 的优选 IP 也会影响 Gemini**：调测中 WS 最终是在客户端更换了“连接 Cloudflare 的 IP”后跑通的，旧 IP 本身不通 Gemini（属客户端设置，服务端脚本无法代改；`verify` 末尾会提示）。
5. **geosite 分类缺失会让 Xray 直接拒绝整个配置**（`illegal domain rule`），所以补丁先写临时文件、真实 `xray -test` 通过后才替换正式配置，并自动降级规则级别。

## 注意事项

- 重新运行 `bash <(curl ... warp-unlock.sh) enable` 会从 `wgcf-profile.conf` 重写 `wireproxy.conf`（双栈、无 `[Resolve]`）。用 `sudo xray-warp warp-install` 或 `sudo xray-warp strategy ipv4` 修复即可。
- `xray fix-config.json` 会把 `config.json` 重置为脚本模板（WARP 出站和规则被清掉）→ 重新执行 `sudo xray-warp patch`。
- `xray update sh`、`xray reinstall` 会覆盖 `/etc/xray/sh` → 重新执行 `sudo xray-warp integrate`。`xray update core/dat`、`xray dns`、`xray log` 不影响补丁。
- `xray update dat` 把 geosite 更新到含 `google-gemini` 后，重跑 `patch` 会自动升级到完整规则级别。
- WARP SOCKS5 只监听 `127.0.0.1:40000`（可能还会共存 `warp-cli` 等其他进程占用同名端口，按 `ss -ltnp | grep 40000` 确认）；不要把端口暴露公网。
- 修改 Xray 配置（patch/unpatch/ws-heartbeat）都会先备份为 `*.bak.<时间戳>`，校验失败自动回滚。

## 目录

```
xray-warp-sh/
├── xray-warp.sh    # 单文件 CLI：WARP 安装/策略/状态/卸载 + Xray 分流补丁 + WS 心跳 + 233boy 菜单接入
├── install.sh      # 安装到 /usr/local/bin/xray-warp
├── LICENSE         # GNU GPL v3 全文
├── LICENSE.MIT     # CatEacc MIT 许可原文
├── NOTICE          # 来源与逐文件许可对照
└── README.md
```

## 许可与致谢

- 本项目整体按 **GNU GPL v3.0** 发布（见 [LICENSE](LICENSE)）。这是因为适配对象 [233boy/Xray](https://github.com/233boy/Xray) 为 GPL-3.0，且 `integrate` 会向该 GPL 程序注入 hook。
- `xray-warp.sh` 的 WARP 安装部分改编自 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh`（**MIT License, Copyright (c) 2026 CatEacc**，原文见 [LICENSE.MIT](LICENSE.MIT)）。MIT 与 GPLv3 兼容，该部分并入本项目后随整体按 GPL-3.0 分发，同时保留其 MIT 版权声明，亦可单独按 MIT 使用。
- 其余部分（Xray 分流补丁、IPv4 解析策略修复、WS 心跳、自检、CLI、菜单集成）为本项目原创，按 GPL-3.0 分发。
- 逐文件许可对照见 [NOTICE](NOTICE)。
