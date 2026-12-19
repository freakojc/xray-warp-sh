# xray-warp-sh

给 [233boy/Xray](https://github.com/233boy/Xray) 一键脚本（多配置布局）加一个 **Cloudflare WARP 解锁分流** 的独立选项：一条命令装好 WARP（WireProxy 本机 SOCKS5 `127.0.0.1:40000`），把 Gemini / Google 相关流量在 Xray 服务端分流到 WARP 出口，并在你升级或使用 233boy 脚本改配置之后**自动把适配补回来**。WARP 安装部分合并自 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh`，并按实际调测结果做了适配和修复。

> 本项目不是 233boy/Xray 的完整分支，而是在其脚本与配置结构上做 WARP 适配的附加工具：**不卸载、不重装 233boy，不动服务端配置、核心二进制、Caddy 与证书。**

## 特性

- **一键安装**：自动装 `wireproxy`（最新 v1.1.x，旧版自动升级）+ `wgcf`，注册免费 WARP，生成 systemd 服务 `cateacc-warp.service`，复用同名服务与 `/etc/cateacc-warp` 目录（可接管已有安装）。
- **修复 Gemini「异常流量 IP A ≠ IP B」**：`wireproxy.conf` 默认写入 `[Resolve] ResolveStrategy = ipv4`，锁死 WARP 出口为单一 IPv4（原理见下方调测结论）。
- **一键修复 `repair`**：幂等补回全部适配——wireproxy 解析策略、Xray 的 `warp-out` 出站与分流规则、WS 入站心跳/嗅探、233boy 菜单 hook、守护单元刷新；只在确有变化时写文件与重启；`--dry-run` 只看不改。
- **自动守护 `guard`**：systemd path 单元监听 `/etc/xray/config.json`、`/etc/xray/conf/*.json`、`/etc/xray/sh/src`、`/etc/cateacc-warp/wireproxy.conf`，变化后自动执行 `repair`。**以后 `xray up` / `xray fix` / `xray change` / `xray update sh` 之后不用再手工补心跳和分流规则。**
- **就地升级 233boy 管理脚本 `upgrade-sh`**：只替换 `/etc/xray/sh`（官方 release 的 `code.zip`），校验不过自动回滚，完成后自动 `repair`。
- **适配 233boy 配置结构**：只改 `/etc/xray/config.json`——追加 `warp-out` 出站（`direct` 保持第一位默认出站），在 `api` 规则之后、`geoip:cn` 等规则之前插入两条规则；三个入站共用，`/etc/xray/conf/*.json` 无需逐个改。
- **安全校验与回滚**：写入前用真实 `/etc/xray/bin/xray run -test -config ... -confdir ...` 校验；不通过不改原配置；重启后非 active 自动回滚。
- **geosite 自动降级**：`geosite:google-gemini` 缺失（旧 geosite.dat）时自动降到 `geosite:google + 显式域名`，再不行降到纯显式域名列表。
- **WS 心跳适配**：给经 Cloudflare 橙云的 WS 入站加 `wsSettings.heartbeatPeriod`（默认 30s）并补齐嗅探 `quic`。
- **接入 233boy 菜单**：`integrate` 在主菜单追加第 11 项「WARP 解锁分流 (xray-warp-sh)」，并支持 `xray warp ...`；`unintegrate` 可逐字节还原上游文件。
- **融合管理 Xray**：`xray-warp update [core|sh|dat]`（走 233boy 自身更新 + 自动 repair）、`xray-warp x <233boy 参数>`（透传 `status`/`log`/`url` 等）、`xray-warp restart`、`xray-warp status`/`verify` 一屏看 WARP + Xray + WS + 守护状态。

## 快速开始

前提：已用 233boy/Xray 安装脚本装好 Xray（存在 `/etc/xray/config.json`、`/etc/xray/conf/`、`/etc/xray/bin/xray`），Ubuntu/Debian + systemd，有 `jq`、`curl`、`python3`。

```bash
# 1) 安装 xray-warp 到 /usr/local/bin/xray-warp
curl -fsSL https://raw.githubusercontent.com/freakojc/xray-warp-sh/main/install.sh | sudo bash
#    （也可以 git clone 后执行 sudo bash install.sh）

# 2) 一键：装 WARP + Xray 分流 + WS 心跳 + 233boy 菜单接入 + 校验重启 + 开启自动守护
sudo xray-warp install

# 3) 端到端自检
sudo xray-warp verify
```

之后日常用法：

```bash
sudo xray up                 # 用 233boy 升级核心；已开 guard 会自动 repair
sudo xray-warp repair        # 没开 guard、或刚用 xray fix/change 改过配置时，手动补回适配
sudo xray-warp upgrade-sh    # 想把 233boy 管理脚本升到官方最新（只换脚本，不动服务端）
sudo xray-warp status        # 看 WARP / 分流 / WS 心跳 / 菜单接入 / 守护状态
```

客户端用**无痕窗口**打开 `https://gemini.google.com` 登录测试；同一会话不要在两个不同节点之间来回切。

## 命令

| 命令 | 作用 |
|---|---|
| `xray-warp` / `xray-warp menu` | 交互菜单 |
| `xray-warp install [--no-xray] [--no-restart] [--no-guard]` | 一键安装：WARP + 全部适配 + 重启 + 开启自动守护 |
| `xray-warp repair [--quiet] [--dry-run] [--no-restart] [--force]` | 幂等修复全部适配（升级 233boy 或改配置后丢失适配时用） |
| `xray-warp guard <enable\|disable\|status>` | systemd path 自动守护：文件变化后自动 `repair` |
| `xray-warp upgrade-sh [标签]` | 就地升级 233boy 管理脚本（只换 `/etc/xray/sh`，失败自动回滚，随后自动 repair） |
| `xray-warp update [core\|sh\|dat]` | 通过 233boy 自身更新核心/脚本/geo 数据，完成后自动 repair |
| `xray-warp x <233boy 参数...>` | 透传 233boy 管理脚本（如 `xray-warp x status`、`x log`、`x url`） |
| `xray-warp restart [all\|xray\|warp]` | 重启服务 |
| `xray-warp warp-install` | 只安装/修复 WARP 服务（不动 Xray） |
| `xray-warp patch [--no-restart]` | 只给 Xray 打 `warp-out` 出站与分流规则（已最新则跳过） |
| `xray-warp unpatch [--no-restart]` | 撤销 Xray 分流补丁（还原到补丁前） |
| `xray-warp ws-heartbeat [秒]` | 给 WS 入站加心跳 `heartbeatPeriod`（默认 30）并补嗅探 `quic` |
| `xray-warp strategy <ipv4\|ipv6\|auto>` | 修改 WARP 的 `[Resolve] ResolveStrategy` 并重启（默认 `ipv4`） |
| `xray-warp integrate` / `unintegrate` | 接入 / 撤销 233boy 主菜单第 11 项与 `xray warp` 分发 |
| `xray-warp status` | 查看 WARP、Xray 补丁、WS 心跳、菜单接入、守护状态 |
| `xray-warp verify` | 端到端自检 |
| `xray-warp uninstall [--purge] [--yes]` | 关闭守护 + 撤销 Xray 补丁 + 卸载 WARP 服务与配置 |

可用环境变量：`WARP_PORT`（40000）、`WARP_DIR`、`WP_BIN`、`WGCF_BIN`、`WARP_SERVICE`、`WARP_RESOLVE_STRATEGY`、`WARP_WS_HEARTBEAT`（30）、`XRAY_CONF`、`XRAY_CONF_DIR`、`XRAY_BIN`、`XRAY_SH_DIR`、`XRAY_MGR_BIN`、`XRAY_WARP_BIN`、`GUARD_PATH_UNIT`、`GUARD_SVC_UNIT`。

## 它对你的 Xray 配置做了什么

233boy/Xray 的 systemd 启动命令是：

```
/etc/xray/bin/xray run -config /etc/xray/config.json -confdir /etc/xray/conf
```

- `/etc/xray/config.json`：`log/dns/api/policy/routing/inbounds(api)/outbounds`，其中 `outbounds` 默认是 `[direct, block]`，规则顺序是 `api → bittorrent → geoip:cn → geosite:openai → geoip:private`。
- `/etc/xray/conf/*.json`：每个文件只含一个 `inbounds`，由 `-confdir` 追加合并。

`repair` / `patch` 在 `config.json` 中：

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

   第一条只对 Google/Gemini 域名屏蔽 UDP 443（QUIC），浏览器自动回退 TCP；第二条把 Gemini/AI Studio/API 及整个 Google 生态送进 `warp-out`，避免同一会话部分请求走 VPS 直连、部分走 WARP 引发风控。

3. 重复执行先按规则签名移除旧规则再插入，不会叠加；`unpatch` 只移除本工具加的出站和规则；用 `jq -S` 做语义比较，**已经是最新时不写文件、不重启**（避免守护抖动）。

另外会修改：

- `/etc/xray/conf/VLESS-WS-*.json`：`streamSettings.wsSettings.heartbeatPeriod` + `sniffing.destOverride` 增加 `quic`（只动含 WS 入站的文件）。
- `/etc/cateacc-warp/wireproxy.conf`：确保 `[Resolve] ResolveStrategy = ipv4`。
- `/etc/xray/sh/src/core.sh`、`help.sh`：注入 `__xray_warp_cli` 钩子、`mainmenu` 第 11 项、`11)` 分支、`warp | w)` 分派与帮助行（有备份，可 `unintegrate` 精确还原）。

## 调测结论（为什么默认值是这样）

1. **双栈 WARP 出口导致 Gemini「异常流量 IP A ≠ IP B」**  
   脚本从 `whyvl/wireproxy` 最新 release 安装，实际拿到 `windtf/wireproxy` v1.1.x。其 `ResolveStrategy=auto` 的规则是：隧道接口同时有 IPv4 与 IPv6 地址时选 `ipv6` 优先——有 AAAA 的域名走 WARP IPv6（`2a09:bac5:...`），只有 A 记录的走 WARP IPv4（`104.28.x.x`）。同一 Google 会话出现两个来源 IP 就触发拦截页。  
   → 修复：写入 `[Resolve] ResolveStrategy = ipv4`；`verify` 连续 3 次检查出口是否稳定为 IPv4。
2. **233boy 会重写配置文件**：`xray fix [name]` / `fix-all` / `xray change ...` 用内置模板重写 `/etc/xray/conf/*.json`（丢掉 `heartbeatPeriod` 与 `quic`），`xray fix-config.json` 重写 `config.json`（丢掉 `warp-out`），`xray update sh` / `reinstall` 覆盖 `/etc/xray/sh`（丢掉菜单 hook）。这些都不碰核心与证书 → 用 `repair`/`guard` 兜住。纯 `xray up`（更新核心）不重写配置，只会 `systemctl restart xray`。
3. **Cloudflare 橙云的 WS 长连接**：CF 对空闲 WebSocket 约 100 秒断开，Xray WS 默认不发 ping（`heartbeatPeriod` 默认 0）→ 服务端入站加 `heartbeatPeriod=30`（Xray `hub.go` 确认入站侧生效）。
4. **客户端连接 Cloudflare 的优选 IP 也会影响 Gemini**：调测中 WS 最终是在客户端更换了“连接 Cloudflare 的 IP”后跑通的，旧 IP 本身不通 Gemini（属客户端设置，服务端脚本无法代改；`verify` 末尾会提示）。
5. **geosite 分类缺失会让 Xray 直接拒绝整个配置**（`illegal domain rule`），所以补丁先写临时 `.json`（Xray 按扩展名识别格式）并用真实 `-test` 通过后，才替换正式配置，且自动降级规则级别。

## 注意事项

- 重新运行 `bash <(curl ... warp-unlock.sh) enable` 会从 `wgcf-profile.conf` 重写 `wireproxy.conf`（双栈、无 `[Resolve]`）→ `sudo xray-warp repair` 或 `xray-warp strategy ipv4` 修回。
- 手动改过 `config.json` 的入站/出站后，`repair` 会保留你的其它内容，只补自己的部分。
- WARP SOCKS5 只监听 `127.0.0.1:40000`，不要暴露公网。
- 修改 Xray 配置（patch/repair/ws-heartbeat）都会先备份为 `*.bak.<时间戳>`，校验或重启失败自动回滚。
- 守护单元里的 `ExecStart` 指向 `/usr/local/bin/xray-warp`；若你把 xray-warp 装在别处，用 `XRAY_WARP_BIN=/path` 再 `guard enable`。

## 目录

```
xray-warp-sh/
├── xray-warp.sh    # 单文件 CLI：WARP 安装/策略/状态/卸载 + Xray 分流补丁 + WS 心跳 + repair/guard + 菜单接入与脚本升级
├── install.sh      # 安装到 /usr/local/bin/xray-warp
├── LICENSE         # GNU GPL v3 全文
├── LICENSE.MIT     # CatEacc MIT 许可原文
├── NOTICE          # 来源与逐文件许可对照
└── README.md
```

## 许可与致谢

- 本项目整体按 **GNU GPL v3.0** 发布（见 [LICENSE](LICENSE)）。这是因为适配对象 [233boy/Xray](https://github.com/233boy/Xray) 为 GPL-3.0，且 `integrate` 会向该 GPL 程序注入 hook。
- `xray-warp.sh` 的 WARP 安装部分改编自 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh`（**MIT License, Copyright (c) 2026 CatEacc**，原文见 [LICENSE.MIT](LICENSE.MIT)）。MIT 与 GPLv3 兼容，该部分随本项目整体按 GPL-3.0 分发，同时保留其 MIT 版权声明，亦可单独按 MIT 使用。
- 其余部分（Xray 分流补丁、`repair`/`guard` 自动修复、IPv4 解析策略修复、WS 心跳、脚本升级、自检、CLI、菜单集成）为本项目原创，按 GPL-3.0 分发。
- 逐文件许可对照见 [NOTICE](NOTICE)。
