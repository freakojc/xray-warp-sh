# xray-warp-sh

给 [233boy/Xray](https://github.com/233boy/Xray) 一键脚本（多配置布局）加一个 **Cloudflare WARP 解锁分流** 的独立选项：一条命令装好 WARP（WireProxy 本机 SOCKS5 `127.0.0.1:40000`），把 Gemini / Google 相关流量在 Xray 服务端分流到 WARP 出口，并在你升级或使用 233boy 脚本改配置之后**自动把适配补回来**。WARP 安装逻辑基于 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh` 改写，并按实际调测结果做了修复。**两份上游脚本（233boy/Xray v1.37、CatEacc warp-unlock.sh）都已原样纳入本仓库 `vendor/` 并随安装落到本机**：上游仓库消失或断网时仍可离线安装/恢复；上游还在维护时可以 `sync` 跟进，`upgrade-sh` 默认仍拉上游最新 release。

> 本项目不是 233boy/Xray 的完整分支，而是在其脚本与配置结构上做 WARP 适配的附加工具：**不卸载、不重装 233boy，不动服务端配置、核心二进制、Caddy 与证书。**

## 特性

- **自带上游快照，离线可用**：`vendor/233boy-xray/`（233boy/Xray v1.37 release 原样，GPL-3.0）和 `vendor/cateacc-warp-unlock/`（CatEacc `warp-unlock.sh` 原样，MIT）随仓库维护，带 `VERSION` 与 `SHA256SUMS`；`install.sh` 会复制到 `/usr/local/share/xray-warp-sh/vendor/`。`upgrade-sh` 默认取上游最新，**失败自动回退内置快照**，`--vendored` 可强制离线安装/恢复，`vendor check` 校验完整性。
- **仍可跟进上游**：`sync` 把 233boy/CatEacc 最新版重新抓回仓库副本的 `vendor/` 并刷新校验和（`--dry-run` 只比较）。`warp-upstream <enable|status|uninstall>` 可直通运行 CatEacc 原版脚本。
- **详细帮助**：`xray-warp help` 看总览，`xray-warp help <命令>` 看单条详解（主题含 env / files / compat），任意命令加 `--help` 等价。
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
#    过程中会询问“解锁 AI 还是流媒体，还是都要”（直接回车默认 AI 全家桶）
sudo xray-warp install

# 也可以直接指定: sudo xray-warp install --profile ai / streaming / all / gemini

# 3) 端到端自检
sudo xray-warp verify
```

之后日常用法：

```bash
sudo xray up                 # 用 233boy 升级核心；已开 guard 会自动 repair
sudo xray-warp repair        # 没开 guard、或刚用 xray fix/change 改过配置时，手动补回适配
sudo xray-warp upgrade-sh    # 想把 233boy 管理脚本升到官方最新（只换脚本，不动服务端）
sudo xray-warp status        # 看 WARP / 分流 / WS 心跳 / 菜单接入 / 守护 / 快照状态
sudo xray-warp help          # 总览帮助；sudo xray-warp help repair 看单条详解
```

客户端用**无痕窗口**打开 `https://gemini.google.com` 登录测试；同一会话不要在两个不同节点之间来回切。

## 命令

| 命令 | 作用 |
|---|---|
| `xray-warp` / `xray-warp menu` | 交互菜单 |
| `xray-warp install [--no-xray] [--no-restart] [--no-guard]` | 一键安装：WARP + 全部适配 + 重启 + 开启自动守护 |
| `xray-warp repair [--quiet] [--dry-run] [--no-restart] [--force]` | 幂等修复全部适配（升级 233boy 或改配置后丢失适配时用） |
| `xray-warp guard <enable\|disable\|status>` | systemd path 自动守护：文件变化后自动 `repair` |
| `xray-warp upgrade-sh [--upstream\|--vendored] [标签]` | 安装/升级 233boy 管理脚本：默认拉上游最新，**失败自动回退内置快照**；`--vendored` 强制离线快照；只换 `/etc/xray/sh`，失败自动回滚，随后自动 repair |
| `xray-warp vendor <status\|check>` | 查看/校验内置两份上游快照（版本、提交、SHA256） |
| `xray-warp sync [--only all\|233boy\|cateacc] [--dest 目录] [--dry-run]` | 维护者：把上游最新重新抓回仓库副本的 `vendor/`，刷新 VERSION 与 SHA256SUMS |
| `xray-warp warp-upstream <enable\|status\|uninstall>` | 直通运行内置的 CatEacc 原版 `warp-unlock.sh`（跑完 enable 记得 `repair`） |
| `xray-warp help [主题]` / `<命令> --help` | 详细帮助（主题：install repair guard upgrade-sh vendor sync update x restart patch unpatch ws-heartbeat strategy integrate unintegrate status verify uninstall warp-install warp-upstream env files compat） |
| `xray-warp update [core\|sh\|dat]` | 通过 233boy 自身更新核心/脚本/geo 数据，完成后自动 repair |
| `xray-warp x <233boy 参数...>` | 透传 233boy 管理脚本（如 `xray-warp x status`、`x log`、`x url`） |
| `xray-warp restart [all\|xray\|warp]` | 重启服务 |
| `xray-warp warp-install` | 只安装/修复 WARP 服务（不动 Xray） |
| `xray-warp patch [--no-restart]` | 只给 Xray 打 `warp-out` 出站与分流规则（已最新则跳过） |
| `xray-warp unpatch [--no-restart]` | 撤销 Xray 分流补丁（还原到补丁前） |
| `xray-warp ws-heartbeat [秒]` | 给 WS 入站加心跳 `heartbeatPeriod`（默认 30）并补嗅探 `quic` |
| `xray-warp strategy <ipv4\|ipv6\|auto>` | 修改 WARP 的 `[Resolve] ResolveStrategy` 并重启（默认 `ipv4`） |
| `xray-warp profile show` / `profile set <档位>` / `profile choose` | 选择哪些服务走 WARP：`ai`（默认）/ `gemini` / `streaming` / `all`；`choose` 是交互选择（AI / 流媒体 / 两者都要） |
| `xray-warp integrate` / `unintegrate` | 接入 / 撤销 233boy 主菜单第 11 项与 `xray warp` 分发 |
| `xray-warp status` | 查看 WARP、Xray 补丁、WS 心跳、菜单接入、守护状态 |
| `xray-warp verify` | 端到端自检 |
| `xray-warp uninstall [--purge] [--yes]` | 关闭守护 + 撤销 Xray 补丁 + 卸载 WARP 服务与配置 |

可用环境变量：`WARP_PORT`（40000）、`WARP_DIR`、`WP_BIN`、`WGCF_BIN`、`WARP_SERVICE`、`WARP_RESOLVE_STRATEGY`、`WARP_WS_HEARTBEAT`（30）、`XRAY_CONF`、`XRAY_CONF_DIR`、`XRAY_BIN`、`XRAY_SH_DIR`、`XRAY_MGR_BIN`、`XRAY_WARP_BIN`、`GUARD_PATH_UNIT`、`GUARD_SVC_UNIT`。

## 自带上游快照：不依赖上游仓库，也能跟进上游

```
vendor/
├── 233boy-xray/           # 233boy/Xray v1.37 release code.zip 原样（GPL-3.0，含 LICENSE/README/VERSION/SHA256SUMS）
└── cateacc-warp-unlock/   # CatEacc/vps-xray-runbook 的 warp-unlock.sh 原样（MIT，含 LICENSE/VERSION/SHA256SUMS）
```

- `install.sh` 会把两份快照复制到 `/usr/local/share/xray-warp-sh/vendor/`；`xray-warp` 依次在
  `$XRAY_WARP_VENDOR_DIR` / `$XRAY_WARP_CATEACC_DIR`、脚本旁的 `vendor/` 里查找。
- **上游还在**：`sudo xray-warp upgrade-sh` 取 233boy 最新 release → 校验 → 替换 `/etc/xray/sh` → 自动 `repair` 注入适配；
  `xray-warp sync`（在仓库目录里运行）把 233boy 最新 release 与 CatEacc 最新 `warp-unlock.sh` 抓回 `vendor/` 并刷新 `SHA256SUMS`、`VERSION`。
- **上游没了 / 断网**：`sudo xray-warp upgrade-sh --vendored` 用内置快照安装/恢复 233boy 管理脚本（`/etc/xray/sh` 缺失也能装），
  随后自动 `repair`；WARP 的安装与修复逻辑本来就在 `xray-warp.sh` 内（不需网络取脚本，只有下载 wireproxy/wgcf 二进制需要网）。
- **应急直通**：`xray-warp warp-upstream status|enable|uninstall` 直接执行内置的 CatEacc 原版脚本；其 `enable` 会把 `wireproxy.conf` 重写回双栈且没有 `[Resolve]`，执行后请 `sudo xray-warp repair`。
- **独立运行**：装好本工具后，233boy 管理脚本的日常操作（`xray info/url/add/change/restart...`）全部本地完成；`xray-warp` 的 `repair/guard/patch/ws-heartbeat/status/verify` 也不访问任何上游仓库（除下载二进制/核心外）。

## 分流档位：AI 和流媒体分开选

WARP 只有一个出口，所以“解锁”在 Xray 里就是“哪些域名走 warp-out”。本项目按服务分组，提供四个档位（写进 `/etc/xray-warp-sh/profile`，升级/重写配置后 `repair` 会按同一档位补回）：

| 档位 | 走 WARP 的服务 | 说明 |
|---|---|---|
| `gemini` | Google 全生态 + Gemini / AI Studio / Gemini API / NotebookLM 等 | 最小改动；不把 OpenAI/Claude/流媒体绕到 WARP |
| `ai`（默认） | `gemini` 的全部 + OpenAI/ChatGPT + Anthropic/Claude | 开箱即用的默认档位；三类 AI 服务共用同一 WARP 出口 |
| `streaming` | Netflix + Disney+ + Spotify（geosite:netflix / disney / spotify + 显式域名） | WARP 是共享出口，流媒体是否真解锁取决于出口 IP 信誉，**需自测**；不保证 |
| `all` | AI + 流媒体 两者都要 | |

使用：

```bash
sudo xray-warp profile show            # 看当前档位与说明
sudo xray-warp profile choose          # 交互选择：1 仅 Gemini / 2 AI / 3 流媒体 / 4 都要
sudo xray-warp profile set all         # 直接指定档位（会重算规则并校验重启）
sudo xray-warp profile set ai          # 只走 AI（含 Gemini/Google + OpenAI + Claude）
```

说明：

- 规则仍按 geosite 可用性自动降级（`google-gemini` → `google` → 纯显式域名），不会因为旧 geosite.dat 写坏配置。
- `gemini` / `ai` / `all` 档位都会把整个 Google 生态一起送进 WARP：Gemini 登录需要 `accounts.google.com`、`gstatic`、`apis` 与 Gemini 使用同一出口，否则 Google 会判“双出口异常流量”。`streaming` 档位只送流媒体，不含 Google/Gemini；如果 AI 和流媒体都要，请选 `all`。
- 被 WARP 的服务不要在同一 Google 会话里与直连混用；切换节点时重新开无痕窗口。
- 想临时只对某个节点生效，可在该次用 `WARP_UNLOCK_PROFILE=streaming xray-warp repair`（不写配置文件）。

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
├── xray-warp.sh                     # 单文件 CLI：WARP 安装/策略/状态/卸载 + Xray 分流补丁 + WS 心跳 + repair/guard
│                                    #   + 菜单接入 + upgrade-sh（上游/内置快照）+ vendor/sync + help
├── install.sh                       # 安装 xray-warp 与 vendor 快照到 /usr/local/{bin,share}
├── vendor/
│   ├── 233boy-xray/                 # 233boy/Xray v1.37 原样快照（GPL-3.0）
│   └── cateacc-warp-unlock/         # CatEacc warp-unlock.sh 原样快照（MIT）
├── LICENSE                          # GNU GPL v3 全文
├── LICENSE.MIT                      # CatEacc MIT 许可原文
├── NOTICE                           # 来源与逐文件许可对照
└── README.md
```

## 许可与致谢

- 本项目整体按 **GNU GPL v3.0** 发布（见 [LICENSE](LICENSE)）。这是因为适配对象 [233boy/Xray](https://github.com/233boy/Xray) 为 GPL-3.0，且 `integrate` 会向该 GPL 程序注入 hook。
- `xray-warp.sh` 的 WARP 安装部分改编自 [CatEacc/vps-xray-runbook](https://github.com/CatEacc/vps-xray-runbook) 的 `warp-unlock.sh`（**MIT License, Copyright (c) 2026 CatEacc**，原文见 [LICENSE.MIT](LICENSE.MIT)）。MIT 与 GPLv3 兼容，该部分随本项目整体按 GPL-3.0 分发，同时保留其 MIT 版权声明，亦可单独按 MIT 使用。
- `vendor/233boy-xray/` 是 233boy/Xray v1.37 的原样快照（**GPL-3.0**，保留其 LICENSE 与 README）；`vendor/cateacc-warp-unlock/` 是 CatEacc `warp-unlock.sh` 原样快照（**MIT, Copyright (c) 2026 CatEacc**，保留其 LICENSE）。
- 其余部分（Xray 分流补丁、`repair`/`guard` 自动修复、IPv4 解析策略修复、WS 心跳、快照安装/校验/同步、自检、CLI/help、菜单集成）为本项目原创，按 GPL-3.0 分发。
- 逐文件许可对照见 [NOTICE](NOTICE)。
