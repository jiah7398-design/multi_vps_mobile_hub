# 方案核验与合规审计报告（Verification & Compliance Audit）

> **审计对象**：
> - 主方案：`README_PROPOSAL.md`（由 `architect` 编写）
> - 调研支撑一：`01_github_ai_bridges_and_clients.md`（由 `gh-bridges` 编写）
> - 调研支撑二：`02_github_isolation_and_keepalive.md`（由 `gh-isolation` 编写）
>
> **审计轮次**：Round 2（复核终审）  
> **最终审计结论**：✅ **全面通过（PASS）— Round 1 全部 3 项主方案缺陷及 3 项调研报告细节均已修正并复核闭环，56/56 个 GitHub 仓库真实有效，6 张 Mermaid 图表、全部 `\$` 价格转义、许可证边界与合规红线均无缺陷，可正式交付。**

---

## 一、审计结果总览（Executive Verdict）

| 审计维度 | 核验覆盖范围 | 当前状态 | 核心结论摘要 |
| :--- | :--- | :---: | :--- |
| **1. GitHub 仓库真实性** | `README_PROPOSAL.md` 最终引用的全部 **56 个** GitHub URL（另加 1 个已归档旧仓库说明 `filebrowser/filebrowser`） | **✅ 56/56 全部真实存在** | **零虚构 URL、零 404 幻觉仓库**。Round 2 新增的 `microsoft/playwright` 与 `lobehub/lobehub` 均已联网核实。 |
| **2. 功能与许可证准确性** | 核心后端、浏览器容器、对象存储与客户端开源协议及特性描述 | **✅ 全面通过（Round 2 已闭环）** | 已修正 L484 许可证风险边界（区分个人自托管 vs 商业/SaaS 替换路径），并在表 1.1 与 BOM 如实标注 AGPL-3.0 / GPL-3.0 / SSPL-1.0 / 无显式 LICENSE；同步修正 `jlesage/docker-firefox` 音频（`WEB_AUDIO=1`）与 `02` 报告中 `ClipCascade` iOS Roadmap 表述。 |
| **3. 业务需求覆盖完整度** | 7 大核心用户诉求端到端映射核查 | **✅ 核心需求 100% 覆盖** | 多 VPS 隔离、多 Meta Muse / Google Gemini 账号、通用 Web/Android 扩展（含 §3.3 L273 补充的 Android-only / iOS 平台边界说明）、亚秒切号防串号、双向聊天/文件/剪贴板与三阶段 MVP 均完整落地。 |
| **4. Mermaid 与格式规范** | `README_PROPOSAL.md` 全部 6 张 Mermaid 图 + 全部价格 `\$` 转义 | **✅ 全部合规通过** | 6 张图（含更新后的图 3 L204）括号/标签均规范加引号、无 HTML 标签、无语法错误；经脚本扫描正文与表格 **0 处未转义 `$`**，20 处价格全部规范写为 `\$`，成本加总完全准确（\$21 / \$79 / \$152）。 |
| **5. 安全与合规红线** | 反机器人/CAPTCHA 绕过、反检测工具选型、人工接管闭环 | **✅ 全面通过（Round 2 已闭环）** | `README_PROPOSAL.md` 与 `02` 报告均已全面移除 `patchright` 推荐并统一改用官方标准 `microsoft/playwright`（Apache-2.0）+ `steel-dev/steel-browser`（Apache-2.0）；`patchright`、`camoufox` 与 `CloakBrowser-Manager` 均已明确标注为**合规不采纳 / 严禁采用**，严格坚守 Human-in-the-Loop 红线。 |

---

## 二、GitHub 仓库真实性与特性/许可证全量核验表（终版 56/56 全部通过）

下表逐一核验 `README_PROPOSAL.md` 中出现的每一个 GitHub 链接（经实时联网检索逐条确认，Round 2 复核已移除 `patchright-python`、新增 `microsoft/playwright` 与 `lobehub/lobehub`）：

### 2.1 Meta Muse 与 Muse Code 生态（8/8 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 1 | `nikships/muse-cli` | ✅ | Python / **MIT**；直连 `muse.ai` Noise-XX WebSocket 个人 VM，全屏 TUI（OpenTUI）+ JSON 输出 | ✅ 通过 |
| 2 | `OpenSWE/muse-bot` | ✅ | TypeScript（`muse-cli` 移植版）/ **MIT**；自动借用 Chrome / `ego lite` Cookie，支持 258 gateway 方法与 JSON 输出 | ✅ 通过 |
| 3 | `duclm1x1/Muse-Chat-MCP` | ✅ | Node.js + Playwright / **MIT**；驱动已登录 Chrome 对接 `wss://hatch.metaaivm.com/v1/noise`，提供 MCP 与 OpenAI 兼容层 | ✅ 通过 |
| 4 | `kleprevost/muse-mcp` | ✅ | Python；MCP Server，支持长任务派发、历史查询与 VM 唤醒状态检查 | ✅ 通过 |
| 5 | `minhquan130599/MuseAI-API` | ✅ | Python；支持原生 OTP 登录、`Noise_XX_25519_AESGCM_SHA256`、音视频生成下载与 512KiB 分片文件上传 | ✅ 通过 |
| 6 | `www222fff/muse2api` | ✅ | 异步 OpenAI 兼容网关（支持文生图/视频、可插拔 CDP 驱动与多号轮询池）；方案正确警示严禁使用多号池 | ✅ 通过 |
| 7 | `Wraient/muse-cc` | ✅ | Go；Muse Code（`muse-spark`）本地反代，支持 `/v1/messages`、`/v1/chat/completions`、`/v1/responses` | ✅ 通过 |
| 8 | `danny-hines/muse-code-bridge` | ✅ | Muse Code 本地 MCP 桥接，支持 Codex/Hermes/OpenCode 代码审查与任务委托 | ✅ 通过 |

### 2.2 Google Gemini 与多账号路由网关（8/8 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 9 | `HanaokaYuzu/Gemini-API` | ✅ | Python `asyncio`；`__Secure-1PSID` Cookie 认证与自动刷新；**实测许可证为 AGPL-3.0** | ✅ Round 2 已补注 AGPL-3.0 边界 |
| 10 | `Nativu5/Gemini-FastAPI` | ✅ | Python FastAPI；基于 `HanaokaYuzu/Gemini-API` 暴露 OpenAI/Responses/原生接口；**仓库根目录无显式开源 LICENSE 文件（附研究教育免责声明）** | ✅ Round 2 已补注无显式 LICENSE 边界 |
| 11 | `Amm1rr/WebAI-to-API` | ✅ | Python / Docker；Gemini WebAPI 与 Playwright 双后端，SSE 流式与诊断端点 | ✅ 通过 |
| 12 | `gzzhongqi/geminicli2api` | ✅ | Python FastAPI / Docker；基于 Gemini CLI OAuth 暴露 OpenAI 与原生 Gemini 接口 | ✅ 通过 |
| 13 | `router-for-me/CLIProxyAPI` | ✅ | Go / **MIT**；统一 OAuth CLI 代理（支持 Codex/Claude Code/Muse Code/Grok Build 等），配套 WebUI | ✅ 通过 |
| 14 | `songquanpeng/one-api` | ✅ | Go + React / **MIT**；经典多渠道 LLM 聚合分发网关 | ✅ 通过 |
| 15 | `QuantumNous/new-api` | ✅ | Go + React / **AGPL-3.0**（含 Section 7 归属声明）；方案标注准确 | ✅ 通过 |
| 16 | `decolua/9router` | ✅ | Node.js / **MIT**；多供应商回退路由；方案正确拒绝其跨号降级池化逻辑 | ✅ 通过 |

### 2.3 浏览器隔离流化与可编程运行时（终版 11/11 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 17 | `linuxserver/docker-chromium` | ✅ | Debian + Chromium + Selkies（3001 HTTPS、`--shm-size=1gb`）；**实测仓库许可证为 GPL-3.0** | ✅ Round 2 已补注 GPL-3.0 边界 |
| 18 | `selkies-project/selkies` | ✅ | WebSockets / WebRTC 低延迟图形流化栈，支持双向剪贴板与 GPU/CPU 编码 | ✅ 通过 |
| 19 | `m1k1o/neko` | ✅ | Docker 虚拟浏览器 WebRTC 串流 / **Apache-2.0** | ✅ 通过 |
| 20 | `jlesage/docker-firefox` | ✅ | 轻量 Docker Firefox + Web GUI / VNC；**实测支持音频播放（`WEB_AUDIO=1`）** | ✅ Round 2 已修正音频表述 |
| 21 | `novnc/noVNC` | ✅ | HTML5 VNC 客户端（配 `websockify`） | ✅ 通过 |
| 22 | `microsoft/playwright` | ✅ | 微软官方标准浏览器自动化框架 / **Apache-2.0**（Round 2 新增，替代 `patchright`） | ✅ Round 2 核验通过 |
| 23 | `steel-dev/steel-browser` | ✅ | AI Agent 开源浏览器沙箱 / **Apache-2.0** | ✅ 通过 |
| 24 | `browserless/browserless` | ✅ | 无头浏览器 Docker 网关；**实测为 SSPL-1.0 / 商业双许可** | ✅ Round 2 已补注 SSPL-1.0 边界 |
| 25 | `Kaliiiiiiiiii-Vinyzu/patchright` | ✅ | 反机器人绕过分叉（已移出推荐栈，仅保留于 L47/L358 作为反面排除示例） | ✅ Round 2 已明确标注合规不采纳 |
| 26 | `daijro/camoufox` | ✅ | 反检测定制 Firefox（已明确列为合规不采纳 / 严禁采用） | ✅ Round 2 已明确标注合规不采纳 |
| 27 | `CloakHQ/CloakBrowser-Manager` | ✅ | 自托管反检测浏览器多 Profile 面板（已撤去模糊措辞，明确列为合规不采纳） | ✅ Round 2 已明确标注合规不采纳 |

### 2.4 云端原生 Android 与串流（6/6 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 28 | `remote-android/redroid-doc` | ✅ | Android-in-Cloud 官方文档与镜像配置（无需 KVM，支持 amd64/arm64、`guest` 软渲染与 NDK/Houdini 转译） | ✅ 通过 |
| 29 | `remote-android/redroid-modules` | ✅ | `binder` / `ashmem` 宿主机树外内核模块 | ✅ 通过 |
| 30 | `NetrisTV/ws-scrcpy` | ✅ | Node.js WebSocket 桥接 `scrcpy-server`，支持 WebCodecs/MSE 解码与多点触控 | ✅ 通过 |
| 31 | `yume-chan/ya-webadb` | ✅ | Tango TypeScript 模块化 ADB / Scrcpy 协议栈，支持自定义传输层与 WebCodecs | ✅ 通过 |
| 32 | `budtmo/docker-android` | ✅ | 强制依赖 `/dev/kvm` 硬件虚拟化，方案淘汰理由核实准确 | ✅ 通过 |
| 33 | `google/android-cuttlefish` | ✅ | Google 虚拟 Android 设备，强制要求 `/dev/kvm` 与 `kvm` 组权限，方案淘汰理由核实准确 | ✅ 通过 |

### 2.5 多 VPS 组网、反向隧道、文件与剪贴板（9/9 + 1 归档 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 34 | `juanfont/headscale` | ✅ | Go / **BSD-3-Clause**；自托管开源 Tailscale 控制面 | ✅ 通过 |
| 35 | `tailscale/tailscale` | ✅ | Go / **BSD-3-Clause**；WireGuard Mesh VPN 客户端与工具链 | ✅ 通过 |
| 36 | `fatedier/frp` | ✅ | Go / **Apache-2.0**；反向隧道（`frps`/`frpc`） | ✅ 通过 |
| 37 | `caddyserver/caddy` | ✅ | Go / **Apache-2.0**；自动 HTTPS/WSS/mTLS 边缘网关 | ✅ 通过 |
| 38 | `tus/tusd` | ✅ | Go / **MIT**；`tus` 断点续传协议官方参考服务端 | ✅ 通过 |
| 39 | `sigoden/dufs` | ✅ | Rust / **MIT & Apache-2.0**；轻量 HTTP/WebDAV/ZIP 断点下载文件服务 | ✅ 通过 |
| 40 | `gtsteffaniak/filebrowser` | ✅ | FileBrowser Quantum 活跃继任分支；同时核实原 `filebrowser/filebrowser` 确已官方归档只读 | ✅ 通过 |
| 41 | `minio/minio` | ✅ | Go；S3 兼容对象存储；**实测为 AGPL-3.0（仅源码社区版分发）** | ✅ Round 2 已补注 AGPL-3.0 边界 |
| 42 | `Sathvik-Rao/ClipCascade` | ✅ | 端到端加密实时剪贴板同步（支持 Win/macOS/Linux/Android；原生 iOS 仍在 Roadmap） | ✅ 通过（`02` 报告 L140 已同步修正） |

### 2.6 监控看门狗与实时推送（7/7 真实）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 43 | `louislam/uptime-kuma` | ✅ | Node.js / **MIT**；自托管在线与容器监控面板 | ✅ 通过 |
| 44 | `healthchecks/healthchecks` | ✅ | Python Django / **BSD-3-Clause**；死手开关心跳监控 | ✅ 通过 |
| 45 | `caronc/apprise` | ✅ | Python / **BSD-2-Clause**；100+ 通道统一通知路由库 | ✅ 通过 |
| 46 | `Finb/Bark` | ✅ | Swift iOS App；走原生 APNs，支持自定义 URL Deep-Link | ✅ 通过 |
| 47 | `Finb/bark-server` | ✅ | Go；Bark 自托管推送服务端 | ✅ 通过 |
| 48 | `binwiederhier/ntfy` | ✅ | Go / **Apache-2.0 & GPL-2.0**；HTTP pub-sub 推送，支持 Action Buttons 与 Android/iOS | ✅ 通过 |
| 49 | `gotify/server` | ✅ | Go / **MIT**；无 FCM 依赖的 WebSocket 实时推送服务端 | ✅ 通过 |

### 2.7 移动端开源参考客户端（7/7 URL 真实，含 `lobehub` 新旧仓库名）

| # | 仓库（`owner/repo`） | 存在性 | 实测核心能力与许可证核验 | 核验状态 |
| :-: | :--- | :-: | :--- | :---: |
| 50 | `Chevey339/kelivo` | ✅ | Flutter / **AGPL-3.0**；协议标注准确 | ✅ 通过 |
| 51 | `CherryHQ/cherry-studio-app` | ✅ | React Native (Expo) / **AGPL-3.0**；协议标注准确 | ✅ 通过 |
| 52 | `rikkahub/rikkahub` | ✅ | Kotlin / **AGPL-3.0**；协议标注准确 | ✅ 通过 |
| 53 | `lobehub/lobe-chat` | ✅ | 旧仓库名（自动重定向至 `lobehub/lobehub`） | ✅ Round 2 已同步标注新仓库名与许可证 |
| 54 | `lobehub/lobehub` | ✅ | 新仓库名，**LobeHub Community License**（Round 2 新增直链核验） | ✅ Round 2 核验通过 |
| 55 | `cogwheel0/conduit` | ✅ | Flutter / **GPL-3.0**；协议标注准确 | ✅ 通过 |
| 56 | `lollipopkit/flutter_server_box` | ✅ | Flutter + Rust / **AGPL-3.0**；协议标注准确 | ✅ 通过 |

---

## 三、用户需求覆盖度逐项审计

| 核心业务需求 | 对应方案章节 | 审计结果 | 核查详情 |
| :--- | :--- | :---: | :--- |
| **1. 多台 Linux VPS 节点统一纳管** | §2.1–2.3, §6.1 | ✅ 完整落地 | 中心控制面 + `Headscale`/`frp` 东西向加密私网 + 单 VPS `Node-Agent` + `Uptime Kuma`/`Healthchecks` 监控 + 手机 Tab 3 节点资源监控与容器启停 |
| **2. 多 Meta Muse 账号支持** | §1.1, §3.1.1 | ✅ 完整落地 | 明确区分 `muse.ai` Hatch VM 与 Muse Code；主通道 `muse-cli`/`muse-bot` Noise-XX 直连（50–120MB）+ Chrome 9222 自动导 `hatch_sess` + `Muse-Chat-MCP` 热备兜底 + `sandbox://workspace/` 与 `delta.presentation` 产物回传 |
| **3. 多 Google Gemini 账号支持** | §1.1, §3.1.2 | ✅ 完整落地 | 1 VPS 锁定 1 Google 账号；`Gemini-API` + `Gemini-FastAPI` 支持 `__Secure-1PSIDTS` 后台自动刷新与多模态上传 + `WebAI-to-API` Playwright 兜底 + `CLIProxyAPI`/`geminicli2api` OAuth 可选通道 |
| **4. 扩展至任意其他 Web 与移动 App** | §3.1.3, §3.2, §3.3 | ✅ 完整落地 | 三层 `AppAdapter`（Tier 1 通用 AI Web 模板 + Tier 2 `Selkies`/`Neko`/`docker-firefox` 任意 Web + Tier 3 `ReDroid` + `ws-scrcpy`/`ya-webadb` ARM64 云手机），§3.3 L273 已清晰注明 Linux 容器仅覆盖原生 Android APK、纯 iOS 应用需走 Web 或物理 iOS/macOS 中继 |
| **5. 手机端实时切号且无 IP 交叉污染** | §2.2, §4.2, §4.3 | ✅ 完整落地 | Drift SQLite 本地优先（<30ms 渲染）+ 单条多路复用 `WSS /v1/mobile/mux`（<100ms 增量同步）+ 懒加载视频流；双层解耦彻底规避手机单 VPN 槽冲突；硬编码 1:1 Sticky Pinning、禁用 Failover、严禁 Exit Node、强视觉防误发色条 |
| **6. 双向聊天、文件与剪贴板传输** | §4.4 | ✅ 完整落地 | 原生流式聊天 + `tus/tusd` 抗弱网断点续传上传 + `MinIO` 离线降级中转 + `dufs` Range 下载 + 严格绑定 `account_id` 的作用域剪贴板（Scoped Clipboard，严禁跨节点广播） |
| **7. 务实分阶段 MVP 路线图与成本预算** | §6.1, §6.2 | ✅ 完整落地 | 1C2G / 2C4G / ARM64 4C8G 三档成本测算算术零误差（\$21 / \$79 / \$152）；Phase 0（2–3 天零代码）→ Phase 1（3–4 周 Flutter + 控制面 MVP）→ Phase 2（4–5 周内嵌 WebRTC/ReDroid）里程碑与验收标准清晰 |

---

## 四、Mermaid 语法与排版格式专项核验

1. **Mermaid 图表核验（`README_PROPOSAL.md` 共 6 张）**：
   - 图 1（L83–151，`flowchart TB`）：所有 subgraph 标题、节点文本、边标签含括号/斜杠处均使用双引号包裹，无 HTML 标签，语法有效 ✅。
   - 图 2（L159–175，`flowchart LR`）：双层网络隔离拓扑，全部标签双引号规范包裹，语法有效 ✅。
   - 图 3（L196–224，`flowchart TB`）：三层可插拔引擎，Round 2 复核 L204 已更新为 `GenAI["其他 AI Web 适配器 (Playwright / Steel-Browser 转 OpenAI SSE)"]`，语法完全有效 ✅。
   - 图 4（L313–339，`sequenceDiagram`）：双向文件/剪贴板时序图，participant、`Note over`、`alt/else/end` 均合法无误 ✅。
   - 图 5（L380–391，`stateDiagram-v2`）：合规保活与人工接管状态机，状态标识符纯英文+下划线，转换说明单冒号清晰无冲突 ✅。
   - 图 6（L436–440，`flowchart LR`）：三阶段演进路线图，双引号规范，语法有效 ✅。
2. **货币 `\$` 转义核验**：
   - 经全文正则扫描，`README_PROPOSAL.md` 正文与表格共计 **20 处** 美元符号（L403–406, L412–414）全部规范写为 `\$`（仅 Bash 代码块 L420 为合法命令替换 `$(uname -r)`），彻底规避 Markdown LaTeX 数学公式误解析 ✅。
   - 调研报告 `02_github_isolation_and_keepalive.md` L44 价格亦规范转义为 `\$3–\$5/月` ✅。

---

## 五、缺陷整改追踪与 Round 2 终审闭环记录

所有 Round 1 派发项均已完成修复并经逐行实测复核，零遗留缺陷：

### `@architect`（`d:\Antigavity saved\proposal\README_PROPOSAL.md`）— ✅ 3/3 闭环通过

1. **【P0 合规必改 — ✅ 已闭环】** L47、L67、L204（Mermaid 图 3）、L234、L244、L480 全部替换为官方标准 `microsoft/playwright`（Apache-2.0）+ `steel-dev/steel-browser`（Apache-2.0）；L47 与 L358 明确将 `patchright`、`camoufox`、`CloakBrowser-Manager` 标注为**合规不采纳 / 严禁采用**。
2. **【P0 事实必改 — ✅ 已闭环】** 表 1.1（L43、L46、L47、L49–51）与 BOM（L64–69）已如实标注全部关键许可证（含 `lobehub/lobe-chat` → `lobehub/lobehub`、LobeHub Community License）；L484 已重写为清晰的“个人自托管 vs 未来闭源商业化/SaaS 替换路径”双轨边界说明。
3. **【P1 事实精度 — ✅ 已闭环】** L254 已修正 `jlesage/docker-firefox` 音频说明（默认关闭、支持 `WEB_AUDIO=1` 开启、1C2G 建议保持关闭）；§3.3 L273 已补充 Tier 3 Android APK 与纯 iOS 应用的平台边界说明。

### `@gh-isolation`（`d:\Antigavity saved\proposal\02_github_isolation_and_keepalive.md`）— ✅ 3/3 闭环通过

1. **【✅ 已闭环】** L29 与 L45 已修正 `jlesage/docker-firefox` 音频描述（`WEB_AUDIO=1`）。
2. **【✅ 已闭环】** L140 已修正 `Sathvik-Rao/ClipCascade` 平台覆盖为 Windows/macOS/Linux/Android（注明原生 iOS 仍在官方 Roadmap）。
3. **【✅ 已闭环】** L32–35、L45、L51 已统一将 `microsoft/playwright`（Apache-2.0）+ `steel-dev/steel-browser`（Apache-2.0）设为唯一合规默认推荐，并将 `patchright`、`camoufox`、`CloakBrowser-Manager` 明确标注为 `【合规不采纳】`（并顺带补充了 L30 `browserless` SSPL-1.0 边界与 L103 Tier 3 Android/iOS 边界）。

---

## 六、最终签收结论（Final Sign-Off）

**✅ APPROVED / PASSED**：`d:\Antigavity saved\proposal\README_PROPOSAL.md` 及其配套两份调研报告已通过全部 5 大维度核验（56/56 真实 GitHub 仓库、完整业务需求覆盖、6 张合规 Mermaid 图表、全部 `\$` 价格转义与算术校验、严格 Human-in-the-Loop 合规红线与准确开源许可证边界），可正式交付用户审阅。
