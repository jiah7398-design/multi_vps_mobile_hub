# GitHub 开源生态调研报告（一）：Meta Muse / Google Gemini 协议桥接、多账号路由与移动端客户端

> **调研范围**：面向“多台 Linux VPS 节点 × 多账号（Meta Muse 个人 AI Agent、Google Gemini 及其他应用）× 移动端实时切号聊天、双向文件/信息传输与合规保活”架构方案，全量核验 GitHub 真实开源仓库。  
> **核验原则**：本文引用的全部 `owner/repo` 仓库名、GitHub 链接、编程语言、开源协议及核心特性均经过联网检索核实，零虚构仓库与夸大功能。

---

## 0. 核心发现与决策速览

在正式展开各项目细节之前，先给出本次调研的 **4 条关键结论**：

1. **Meta Muse（`muse.ai` / Hatch VM）已形成成熟的非官方直连与浏览器自动化双生态**：社区已完整逆向其底层加密 WebSocket 传输（`wss://hatch.metaaivm.com/v1/noise`，采用 `Noise_XX_25519_AESGCM_SHA256` + Protobuf 帧）与认证 Cookie（`hatch_sess`）。**直连协议路线**（如 [`nikships/muse-cli`](https://github.com/nikships/muse-cli)、[`OpenSWE/muse-bot`](https://github.com/OpenSWE/muse-bot)）单实例内存占用极低，且原生支持流式增量、图片/文件下载以及 Goals/Feed/Workspace 操作；**浏览器自动化路线**（如 [`duclm1x1/Muse-Chat-MCP`](https://github.com/duclm1x1/Muse-Chat-MCP)）则适合借助持久化 Chromium Profile 自动保活与应对前端协议小幅变动。
2. **必须区分“个人代理版 `muse.ai`（Hatch VM）”与“编码订阅版 Muse Code（`muse-spark`）”**：[`Wraient/muse-cc`](https://github.com/Wraient/muse-cc) 和 [`danny-hines/muse-code-bridge`](https://github.com/danny-hines/muse-code-bridge) 面向的是 Meta Muse Code 编码订阅接口，而用户个人 AI Agent 日常对话、文件沙箱与长期养号目标对应的是 `muse.ai`（Hatch VM）生态。
3. **Google Gemini 网页版与 CLI OAuth 均有成熟桥接，但严禁照搬“池化轮询（Pooled Rotation）”**：[`HanaokaYuzu/Gemini-API`](https://github.com/HanaokaYuzu/Gemini-API) 已解决 `__Secure-1PSIDTS` 后台自动刷新、文件/图片上传与出站代理绑定；[`router-for-me/CLIProxyAPI`](https://github.com/router-for-me/CLIProxyAPI) 支持 OAuth 托管与 `session-affinity`。但在本方案中，**必须采用“每台 VPS 独立部署单账号桥接 + 移动端/控制面按账号显式直连”的 1 对 1 粘性固定（Sticky Pinning）模式**，绝不能将多号池化混跑或跨号自动 Failover，否则会破坏个人 Agent 上下文并导致出口 IP 串号风控。
4. **移动端目前没有“聊天 + 多 VPS 运维 + 文件同步 + 实时可视化接管”四合一现成开源 App**：AI 客户端（[`Chevey339/kelivo`](https://github.com/Chevey339/kelivo)、[`CherryHQ/cherry-studio-app`](https://github.com/CherryHQ/cherry-studio-app)、[`rikkahub/rikkahub`](https://github.com/rikkahub/rikkahub)、[`lobehub/lobe-chat`](https://github.com/lobehub/lobe-chat)）擅长流式聊天与 MCP，却缺乏 VPS 节点健康度、Cookie 存活状态、双向 VPS 文件/剪贴板同步和内嵌 WebRTC 人工接管；服务器客户端（[`lollipopkit/flutter_server_box`](https://github.com/lollipopkit/flutter_server_box)）擅长多 VPS 监控、Docker 启停与 SFTP 文件传输，却没有 AI 对话界面。**最佳实践为：Phase 0 组合复用现成客户端快速跑通，Phase 1–2 参考 `kelivo` + `flutter_server_box` 架构自研统一 Flutter 移动端中枢。**

---

## 第一部分：Meta Muse（`muse.ai` / Hatch VM 与 Muse Code）开源桥接生态

### 1.1 Meta Muse 底层协议、认证与文件机制剖析

根据社区多个已验证开源实现（`nikships/muse-cli`、`OpenSWE/muse-bot`、`duclm1x1/Muse-Chat-MCP`、`minhquan130599/MuseAI-API`、`www222fff/muse2api`）的逆向与工程实践，Meta Muse 个人代理（`muse.ai`，内部项目代号 **Hatch**）具有以下核心机制：

| 层次 | 关键机制说明 | 对多 VPS 节点部署的工程含义 |
| :--- | :--- | :--- |
| **云端运行环境** | 每个用户账号绑定独立的云端个人沙箱环境（Cloud Hypervisor 虚拟机 + `systemd-nspawn` 容器，后端域名为 `metaaivm.com` / `hatch.metaaivm.com`） | 每个账号天生是**强有状态（Stateful）**的个人工作空间，包含独立记忆、Goals、Feed 与 `sandbox://workspace/` 文件系统，不能像无状态推理 API 那样随机切换账号 |
| **身份认证（Auth）** | 依赖已登录浏览器的核心会话 Cookie，尤其是 **`hatch_sess`**（通常带 `httpOnly` 标记），辅以 `hatch_native_auth_device`、`hatch_gw` 等字段；部分客户端支持原生 OTP 登录流 | 可通过两种方式获取并续期：① 在 VPS 上运行带 `--remote-debugging-port=9222` 的持久化 Chromium，由桥接器自动导出 `cookies.txt` / `storage_state.json`；② 登录态失效时推送告警到手机，用户通过 WebRTC 远程可视化桌面手动重新登录后自动落盘 |
| **实时通信传输** | 官方无公开 REST API，采用加密 WebSocket 通道 `wss://hatch.metaaivm.com/v1/noise`，握手与加密协议为 **`Noise_XX_25519_AESGCM_SHA256`**，载荷采用 **Protobuf** 帧封装 | 纯协议客户端（Python/TypeScript）无需常驻浏览器即可保持低内存长连接；而浏览器驱动型客户端则直接复用 Chrome 自身已建立的 WebSocket 通道 |
| **流式聊天（Streaming）** | 原生协议通过 `chat.stream` 推送 **`delta.text_append`**（增量文本块）与 **`delta.message_done`**（完整消息结束）；浏览器自动化路线则通过监听 DOM 气泡文本变化与静默期判定（quiet-period）回传 SSE 流 | 协议直连路线延迟极低、无 DOM 抓取抖动，易于转换为标准 SSE / WebSocket 推给手机 App |
| **图片与文件双向处理** | 协议层通过 **`delta.presentation`** 事件分发富媒体负载（含 `image` 类型的 `data.images[]`、`file` 类型的 `data.file`、链接与浏览器任务）；文件存放在个人沙箱 `sandbox://workspace/<path>`，支持客户端上传附件及通过 `send --download` / `email.attachment.get` 拉取产物 | 结合每台 VPS 上的轻量 `Node-Agent`，可将手机上传的文件先落盘到 VPS 再发给 Muse，并将 Muse 生成的文档/图片/视频产物直接回传到手机相册或文件管理器 |

### 1.2 已验证 Meta Muse 开源仓库全景对比

| 仓库（GitHub 链接） | 定位与路线 | 技术栈 / 协议 | 认证方式 | 流式聊天 | 图片/文件与扩展能力 | 优缺点与 VPS 适配度 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| [**nikships/muse-cli**](https://github.com/nikships/muse-cli) | 个人 `muse.ai` 协议直连 CLI + 全屏 TUI（核心参考标杆） | Python / **MIT** | HTTPS Cookie（`hatch_sess`）直连 Noise-XX WS | 原生 `chat.stream`（`delta.text_append` / `message_done`） | 支持 `sandbox://workspace/` 文件交互、`send --download`、附件解码、图片 `delta.presentation`；完整支持 Chat/Feed/Goals/Ideas/Tasks/Mail/Files 视图 | **极佳（推荐核心参考/嵌入）**：无浏览器内存开销（约 50–120 MB），全指令结构化 JSON 输出极易封装为 VPS Node-Agent RPC；缺点是 Meta 若变更 Protobuf/Noise 协议需跟进上游更新 |
| [**OpenSWE/muse-bot**](https://github.com/OpenSWE/muse-bot) | `nikships/muse-cli` 的 TypeScript 移植版 CLI | TypeScript (Node.js) / **MIT** | **自动提取浏览器 Cookie**（通过 `agent-browser` 连接 Chrome 9222 调试口或 `ego-browser`，以 `mode 600` 写入 `~/.config/muse-bot/cookies.txt`），支持手动粘贴降级 | 原生协议流式交互 | 支持主对话、Side-Chat、Goals、Feed 管理与脚本化调用 | **极佳（推荐参考其 Cookie 自动提取链）**：Node/TS 技术栈与 Playwright 生态天然同构，免手工抠取 `httpOnly` Cookie，极适合与 VPS 常驻浏览器联动 |
| [**kleprevost/muse-mcp**](https://github.com/kleprevost/muse-mcp) | 轻量级本地 `stdio` MCP Server | Python / **MIT** | 复用上游 `muse-cli` 的认证、VM 发现与 Noise WS 机制 | 依托 `muse-cli` 传输层 | 将浏览、调研与文件任务作为标准 MCP 工具暴露给 Claude/Cursor 等外部 Agent | **良（适合作为 Agent 工具层）**：架构干净不臃肿；但默认是 `stdio` 面向桌面 MCP 客户端，移动端需再包一层 HTTP/SSE 网关 |
| [**duclm1x1/Muse-Chat-MCP**](https://github.com/duclm1x1/Muse-Chat-MCP) | MCP Server + OpenAI 兼容 HTTP Shim | JavaScript (Node.js `.mjs` + Playwright) / **MIT** | Playwright 驱动已登录 Chromium，持久化用户目录 / `storage_state.json`（含 `hatch_sess`），并结合 `@noble/*` 等自定义传输与浏览器兜底 | 串行队列 + 响应增量/静默检测，对外提供 `/v1/chat/completions` 与 MCP（`muse_chat`/`muse_status`） | 支持链接、图片分析及多模态上下文数据载荷 | **良（稳健兜底方案）**：暴露标准 OpenAI 接口可直接接入现有手机客户端；但每个 Chromium 实例占用约 400–900 MB 内存，且单浏览器 Profile 需串行排队 |
| [**www222fff/muse2api**](https://github.com/www222fff/muse2api)（含镜像 [`czg86389-hub/muse2api`](https://github.com/czg86389-hub/muse2api)） | OpenAI 兼容异步反代网关 | 异步 Web 网关 + 可插拔 Driver（含浏览器 CDP Headless 驱动） | 处理 `hatch_sess`、`hatch_native_auth_device` 等 Cookie，支持过期自动刷新 | `/v1/chat/completions` 流式输出 | 支持对话、文生图（`/v1/images/generations`）、文生视频与图生视频接口（`/v1/videos`） | **中（参考价值高，切忌直接用其多号池化）**：多模态生图/生视频封装全面；但内置的多号轮询池不适合 1 对 1 养号场景，若采用需强制拆分为单 VPS 单账号实例 |
| [**minhquan130599/MuseAI-API**](https://github.com/minhquan130599/MuseAI-API) | 非官方 Python 协议客户端 | Python | 原生 OTP 认证 + Noise-XX WebSocket（`Noise_XX_25519_AESGCM_SHA256`）+ Protobuf 帧 | 底层协议直接收发 | 支持文生视频、图生视频任务提交、进度轮询与媒体产物直接下载 | **中（补充协议参考）**：原生 OTP 与媒体下载实现极具参考价值，可补足 `muse-cli` 的视频生成与免浏览器认证场景 |
| [**Kutuyyy/Muse-on-9Router-Hermes-Agent-ai**](https://github.com/Kutuyyy/Muse-on-9Router-Hermes-Agent-ai) | Muse + 9Router + Hermes Agent 胶水配置栈 | Python / 配置桥接 | 依托上游 9Router 与 Muse 桥接队列 | OpenAI 兼容聊天补全路由 | 演示如何将 Muse 纳入多模型 Agent 路由与限流容灾管线 | **参考定位**：偏向编码/多模型聚合与配额回退演示，而非专用多 VPS 隔离管理工具 |
| [**Wraient/muse-cc**](https://github.com/Wraient/muse-cc) | **Muse Code（`muse-spark`）** 订阅本地反代 | Go | 使用 Meta Muse Code 账号登录态直连上游，无需外部计费 API Key | 原生支持 Anthropic `/v1/messages`、OpenAI `/v1/chat/completions`、Codex `/v1/responses` | 内置启动器映射到 `muse-spark-1.3-contributor` 模型 | **注意业务边界**：面向 **Muse Code 编程订阅**而非 Hatch 个人代理 VM；若用户同时拥有 Muse Code 订阅，可在 VPS 上作为独立代码模型通道接入 |
| [**danny-hines/muse-code-bridge**](https://github.com/danny-hines/muse-code-bridge) | **Muse Code** 本地 MCP 桥接器 | MCP Bridge | 支持账号凭证或显式 Meta Model API Key 双模式认证 | MCP 委托调用 | 面向 Codex、Hermes、OpenCode 的代码审查与任务委托 | **注意业务边界**：同样属于 Muse Code 编码生态，不负责 `muse.ai` Hatch 个人聊天与文件工作区 |

### 1.3 Meta Muse 桥接的工程取舍：直连协议 vs. 浏览器驱动

针对用户的 **低成本多 Linux VPS（如 1C2G 或 2C4G）** 场景，单一路径均有短板，最佳实践是**主备协同**：

- **日常对话、文件收发与低频保活心跳（主通道）**：采用 **`nikships/muse-cli`（Python）或 `OpenSWE/muse-bot`（TypeScript）的直连 Noise-XX WebSocket 协议**。单 VPS 仅消耗数十 MB 内存，即使在 1C2G 小鸡上也能 7×24 小时稳定常驻，且能原生读写 `sandbox://workspace/` 文件与 Goals/Feed 状态。
- **首次登录、Cookie 续期与协议降级兜底（辅助通道）**：每台 VPS 配备一个持久化 Chromium Profile（按需冷启动或轻量常驻，参考 `OpenSWE/muse-bot` 的 Chrome 9222 自动导出与 `duclm1x1/Muse-Chat-MCP` 的 `storage_state.json` 模式）。平时关闭或休眠浏览器以省内存；一旦 `hatch_sess` 即将过期或触发人机验证，立刻唤醒该 VPS 的远程可视化容器，推送通知至用户手机完成人工登录，随后自动导出最新 Cookie 给直连守护进程无缝接续。

---

## 第二部分：Google Gemini 桥接与通用多账号路由网关调研

### 2.1 Google Gemini 网页会话与 CLI OAuth 开源桥接项目

Google Gemini 在个人多账号体系下主要有两条非付费 API 路径：**网页版会话 Cookie（`gemini.google.com`）** 与 **官方 Gemini CLI OAuth 授权**。已核验的 GitHub 开源项目如下：

| 仓库（GitHub 链接） | 接入模式 | 技术栈 / 协议 | 认证与保活机制 | 文件/多模态与流式能力 | 优缺点与 VPS 适配度 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| [**HanaokaYuzu/Gemini-API**](https://github.com/HanaokaYuzu/Gemini-API) | Gemini 网页版异步逆向库（核心底座） | Python (`asyncio`) | 提取浏览器 Cookie（`__Secure-1PSID` 与 `__Secure-1PSIDTS`）；**内置后台自动刷新 `__Secure-1PSIDTS`**，支持 `GEMINI_COOKIE_PATH` 持久化存储防重启失效；支持显式配置出站代理 | 支持 `generate_content` 传入本地图片/文档/多文件列表、ImageFx 生图、工具调用与 Google Search Grounding | **极佳（推荐作为 VPS Gemini 适配器内核）**：纯 Python 异步零浏览器开销，Cookie 自动轮转保活机制成熟，天然适合“每 VPS 绑定 1 个 Google 账号” |
| [**Nativu5/Gemini-FastAPI**](https://github.com/Nativu5/Gemini-FastAPI) | Gemini 网页版 OpenAI/原生 HTTP 网关 | Python (FastAPI) | 复用已登录会话 Cookie（常与 `HanaokaYuzu/Gemini-API` 生态联动） | 同时暴露 OpenAI `/v1/chat/completions`、Responses API 与 Gemini 原生 `generateContent` 接口 | **极佳（开箱即用 HTTP 服务层）**：可直接部署在单台 VPS 上作为该账号的专属 OpenAI 兼容服务端 |
| [**Amm1rr/WebAI-to-API**](https://github.com/Amm1rr/WebAI-to-API) | 浏览器原生 AI 运行时 + Web 面板 | Python / Docker（支持 WebAPI 后端与 Playwright 浏览器双运行时） | 支持 Web 会话与浏览器自动化双引擎 | 标准 `/v1/chat/completions`、SSE 流式响应、多轮会话续接、诊断接口与 Docker 一键部署 | **良（适合作为多引擎兜底）**：当纯 Cookie 逆向接口临时受限时，可切换至 Playwright 浏览器运行时维持可用性 |
| [**gzzhongqi/geminicli2api**](https://github.com/gzzhongqi/geminicli2api) | Gemini CLI OAuth 转 API 代理 | Python (FastAPI) | 基于 Google 官方 Gemini CLI OAuth 凭证 | 同时暴露 OpenAI 兼容接口与原生 Gemini API，利用 Gemini CLI 免费额度 | **良（适合编程/高额度对话）**：OAuth 刷新比网页 Cookie 更稳定，但缺少 `gemini.google.com` 网页版个人历史记录与部分消费级功能 |
| [**Sophomoresty/gemini-web2api**](https://github.com/Sophomoresty/gemini-web2api) / [**FarisHijazi/gemini-web-api**](https://github.com/FarisHijazi/gemini-web-api) | 轻量级 Gemini 网页转 OpenAI REST 服务 | Python / Node 轻量封装 | 浏览器 Cookie 认证，内置多账号/回退机制 | 支持流式输出与 `/v1/chat/completions`，可直接对接 OpenWebUI/Cline/Cursor | **中（轻量备选）**：部署快捷；同样需禁用多号自动回退以防串号 |

### 2.2 通用多账号路由与订阅代理网关对比

| 仓库（GitHub 链接） | 核心定位 | 技术栈 / 协议 | 认证与上游能力 | 多账号策略与粘性/代理支持 | 适用场景评估 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| [**router-for-me/CLIProxyAPI**](https://github.com/router-for-me/CLIProxyAPI)（配套面板 [`Cli-Proxy-API-Management-Center`](https://github.com/router-for-me/Cli-Proxy-API-Management-Center)） | 通用 CLI/订阅转标准化 API 网关 | Go（管理面板为 TypeScript / Next.js）/ **MIT** | 完整托管 OAuth 授权循环与自动 Token 刷新；覆盖 Gemini CLI、Antigravity、ChatGPT Codex、Claude Code、**Muse Code**、Grok Build 等，输出 OpenAI/Gemini/Claude/Codex 协议 | 支持 `round-robin` 与 `fill-first`；原生提供 **`session-affinity: true`**（依据 `X-Session-ID`、`metadata.user_id`、`Session_id` 等自动粘滞会话）；支持全局及单账号维度 `proxy-url`（HTTP/SOCKS5）防 OAuth IP 漂移 | **极高价值**：Go 单二进制极省资源，MIT 协议无传染性；既可每 VPS 跑一个独立单号实例，也可作为统一 OAuth 订阅接入层 |
| [**decolua/9router**](https://github.com/decolua/9router) | 本地优先 AI 编码路由与 Token 省流代理 | JavaScript / Node.js (Next.js) / **MIT** | 接入 40+ 订阅/免费/廉价供应商，面向 Claude Code、Cursor、Cline、Codex 等客户端 | 3 层智能回退（订阅 -> 廉价 -> 免费）、多号轮询池化、RTK 上下文压缩；社区正在推进按 API Key 细粒度映射账号 | **适合编程聚合，不适合主控路由**：核心基因是“跨号跨厂商自动降级省钱”，与“严格锁死单个个人账号+固定 VPS IP”目标背道而驰 |
| [**QuantumNous/new-api**](https://github.com/QuantumNous/new-api) | 全功能自托管 AI 网关与控制面 | Go + React / **AGPL-3.0** | 统一 OpenAI、Claude、Gemini 等主流上游协议，带 Web 控制台、配额计费、审计日志与插件体系 | 基于 **Channel（渠道）— Group（分组）— Token（令牌）** 三层模型；每个渠道可配置独立 `base_url` / 代理出口与模型重定向，支持优先级/权重路由 | **适合作为 Phase 0 聚合网关**：通过“1 渠道 = 1 独立分组 = 1 专属模型别名”配置，可强制实现手动切号；注意 AGPL-3.0 强传染性（仅限自用或开源） |
| [**songquanpeng/one-api**](https://github.com/songquanpeng/one-api) | 经典开源大模型 API 聚合分发系统 | Go + React / **MIT** | 支持主流 LLM 接口统一转 OpenAI 格式 | 同为 Channel / Group / Token 模型，支持分组隔离与渠道测试 | **MIT 协议轻量替代**：若只需极简的统一聚合入口且规避 AGPL，可在控制面部署 `one-api` 指向各 VPS 的独立桥接端点 |

### 2.3 核心架构辨析：严格 1 对 1 账号-VPS 粘性固定（Sticky Pinning）vs. 账号池轮询（Pooled Rotation）

这是整个系统成败的分水岭。大多数 GitHub 热门路由器（`9Router`、默认模式下的 `CLIProxyAPI`、`muse2api`、`one-api`/`new-api` 默认池）都是为**“把多个廉价/免费额度池化成一个大水池给无状态请求用”**设计的，但这与用户**“多台 VPS 养号 + 手机端实时人工切换指定账号 + 双向文件协作”**存在根本冲突：

```mermaid
flowchart LR
    subgraph Bad["❌ 模式一：中心化池化轮询（Pooled Rotation - 不适用）"]
        M1["手机 App"] --> GW1["单一中心网关（单 IP / 共享代理池）"]
        GW1 -->|"Round-Robin / 自动 Failover"| Pool["账号 A / B / C 混池"]
        Pool -->|"同 IP 并发 + 串号切换"| Risk["风控连坐 / Cookie 失效 / 个人 VM 上下文撕裂"]
    end

    subgraph Good["✅ 模式二：1 对 1 账号-VPS 粘性固定（Sticky Pinning - 推荐）"]
        M2["手机 App（手动账号切换器）"] -->|"选定 Muse-US01"| N1["VPS-01 专属 Node-Agent（固定 IP-1）"]
        M2 -->|"选定 Gemini-JP02"| N2["VPS-02 专属 Node-Agent（固定 IP-2）"]
        M2 -->|"选定 App-SG03"| N3["VPS-03 专属 Node-Agent（固定 IP-3）"]
        N1 --> A1["Muse 账号 1（独立 Hatch VM + 独立 Profile）"]
        N2 --> A2["Gemini 账号 2（独立 Cookie + 独立 Profile）"]
        N3 --> A3["其他应用账号 3（独立容器 + 独立环境）"]
    end
```

| 对比维度 | 账号池轮询（Pooled Rotation） | 1 对 1 账号-VPS 粘性固定（Sticky Pinning） |
| :--- | :--- | :--- |
| **适用业务类型** | 无状态纯文本补全、批量爬虫/压测、追求免费额度最大化 | **个人 AI Agent（Meta Muse Hatch VM）、带记忆的 Gemini 个人号、多账号长期合规养号** |
| **出口 IP 与指纹隔离** | 差：多账号从中心节点同 IP 发出，或代理池漂移触发风控挑战（如 `__Secure-1PSIDTS` 骤废、`hatch_sess` 登出） | **极强**：认证、Cookie 刷新、浏览器指纹、聊天与文件传输全部严格锁定在对应 VPS 本机固定 IP |
| **状态与文件连续性** | 破坏性大：Failover 切号后，上一轮传到 Muse VM 沙箱里的文件或 Gemini 历史对话全部丢失 | **完全一致**：用户显式选择“VPS-01 / Muse 号 A”，所有对话、文件、剪贴板与远程桌面均严格落在同一隔离舱 |
| **异常与验证处理** | 静默跳过故障号继续轮询，用户无感知直到整池耗尽 | **精准告警 + 人工接管**：明确提示“VPS-02 的 Gemini 号需重新验证”，一键打开该 VPS 实时画面手动处理 |

**利用现有开源项目落地 Sticky Pinning 的三种可行工程模式：**

1. **模式 A（强烈推荐，架构最干净）：分布式每 VPS 独立单账号桥接 + 手机直连内网网格**
   - 每台 VPS 上只运行对应账号的独立桥接服务（例如 VPS-01 跑 1 个 `muse-cli`/`Muse-Chat-MCP`，VPS-02 跑 1 个 `Gemini-FastAPI` + `HanaokaYuzu/Gemini-API`），通过 Tailscale / Headscale 或 mTLS 暴露给手机端。
   - **优势**：零中心化转发瓶颈、100% 原生固定 IP 出口、VPS 本地文件与聊天共享同一文件系统，单台 VPS 故障绝不影响其他账号。
2. **模式 B（适合 Phase 0 兼容标准 OpenAI 手机客户端）：`new-api` / `one-api` 强制“单渠道单分组 + 唯一模型别名”**
   - 在每台 VPS 上仍部署独立桥接服务，但在一台轻量控制面 VPS 上部署 `QuantumNous/new-api` 或 `songquanpeng/one-api` 作为统一目录入口。
   - 关键配置铁律：**为每个 VPS 账号创建独立 Channel（`base_url` 指向该 VPS 内网地址）+ 唯一模型别名（如 `vps01-muse`、`vps02-gemini-pro`），严禁将两个账号放入同一模型池，并关闭跨渠道重试/Failover**。这样用户在任何标准 OpenAI 手机 App 中切换“模型名称”即等价于精准切换账号与 VPS。
3. **模式 C（仅作为 OAuth 集中管理补充）：`CLIProxyAPI` 的 `session-affinity: true` + 单账号独立 `proxy-url`**
   - 若用户有多个仅走 Gemini CLI / Muse Code OAuth 的账号且不想逐台部署应用，可在中心节点运行 `router-for-me/CLIProxyAPI`，为每个账号单独绑定指向对应 VPS 的 SOCKS5 `proxy-url` 并开启 `session-affinity: true`。但对于需要同步 VPS 文件或弹窗人工接管的网页/桌面应用，仍强烈优先模式 A。

---

## 第三部分：移动端开源 AI 聊天与多 VPS 客户端调研

### 3.1 已验证 GitHub 开源移动端项目全景对比

| 仓库（GitHub 链接） | 定位 | 技术栈 | 支持平台 | 开源协议 | 多模型/自定义 Endpoint | MCP 支持 | 文件/多模态传输 | 多 VPS 运维与远程接管 |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| [**Chevey339/kelivo**](https://github.com/Chevey339/kelivo) | 全平台原生 AI 聊天客户端 | **Flutter / Dart** | Android, iOS, macOS, Win, Linux | **AGPL-3.0** | 极强（支持多 Provider 与自定义 OpenAI 兼容节点快速切换） | **原生支持** | 支持附件与工作区文件处理 | 无 VPS 节点监控、无 SFTP、无 WebRTC 接管 |
| [**CherryHQ/cherry-studio-app**](https://github.com/CherryHQ/cherry-studio-app)（桌面端 [`cherry-studio`](https://github.com/CherryHQ/cherry-studio)） | Cherry Studio 官方移动客户端 | **Expo + React Native**（含定制原生模块） | Android, iOS | **AGPL-3.0** | 极强（多供应商、自定义 Agent 与桌面端配对同步） | **原生支持** | 图片、生图历史、文件库管理与导出 | 无 VPS 节点监控、无 SFTP、无 WebRTC 接管 |
| [**rikkahub/rikkahub**](https://github.com/rikkahub/rikkahub) | Android 原生极客 AI 客户端 | **Kotlin / Jetpack Compose** | **Android 为主**（配 Web 伴侣） | **AGPL-3.0** | 极强（支持消息分支、智能记忆、多 API 端点） | **原生支持** | 支持附件 + **内置 proot 轻量 Linux Agent 工作区** | 无 iOS 原生版；无多 VPS 运维与 WebRTC 接管 |
| [**chatboxai/chatbox**](https://github.com/chatboxai/chatbox) | 跨平台 AI 客户端社区版 | **React + TS + Electron + Capacitor (WebView)** | Android, iOS, Desktop, Web | **GPL-3.0** | 强（主流厂商 + 自定义兼容 API、本地隐私存储） | 社区版偏基础对话 | 图片生成、Markdown/LaTeX、文档附件 | 基于 Capacitor WebView，底层音视频 WebRTC 与 SFTP 扩展性能弱于 Flutter/原生 |
| [**lobehub/lobe-chat**](https://github.com/lobehub/lobe-chat)（现仓库名 [`lobehub/lobehub`](https://github.com/lobehub/lobehub)） | 现代化自托管 AI Agent 工作台 | **Next.js / TypeScript (PWA)** | 移动端 PWA + 桌面端 | **LobeHub Community License**（个人/自托管免费，商用衍生受限） | 极强（自定义 Provider、多模型、多端云同步） | **原生支持 + MCP 市场** | 依托 PostgreSQL + **S3/MinIO/R2 对象存储**实现完善文件上传与知识库 | PWA 在 iOS 后台保活、系统分享菜单、剪贴板无缝同步与 SSH/SFTP 上受浏览器沙箱限制 |
| [**open-webui/open-webui**](https://github.com/open-webui/open-webui) + [**cogwheel0/conduit**](https://github.com/cogwheel0/conduit) | 自托管 AI 底座 + Flutter 原生移动客户端 | 后端 Python/Svelte；`conduit` 为 **Flutter (Dart + Riverpod)** | Android, iOS, Desktop | `conduit` 为 **GPL-3.0** | 支持 Open WebUI、Ollama、LibreChat 与 OpenAI 兼容接口 | 由后端 Open WebUI 扩展 | 支持系统级分享与多模态对话 | 偏重单一自托管后端交互，缺乏多 VPS 独立节点状态与远程接管视图 |
| [**RonasIT/open-webui-react-native**](https://github.com/RonasIT/open-webui-react-native) / [**ValerioNeriGit/open-webui-flutter**](https://github.com/ValerioNeriGit/open-webui-flutter) | Open WebUI 社区原生客户端 | React Native / Flutter | Android, iOS | 开源社区项目 | 对接自托管 Open WebUI（支持 OAuth/SSO、语音听写、流式输出） | 依托 Open WebUI 后端 | 常规图文对话 | 同上，强绑定 Open WebUI 后端形态 |
| [**lollipopkit/flutter_server_box**](https://github.com/lollipopkit/flutter_server_box) | 多 VPS 服务器监控与运维工具箱 | **Flutter + Rust** | Android, iOS, macOS, Win, Linux | **AGPL-3.0** | 无 AI 聊天功能 | 无 | **极强**：内置 **SFTP/SCP 双向文件浏览器**、冲突检测远程编辑器 | **多 VPS 移动端标杆**：实时 CPU/RAM/磁盘/网络监控、SSH/Mosh 终端、**Docker/Podman 容器启停与日志**、生物识别与推送告警 |

### 3.2 重点客户端深度拆解

1. **[`Chevey339/kelivo`](https://github.com/Chevey339/kelivo)（最值得优先复用/借鉴的 Flutter AI 客户端）**
   - **亮点**：纯 Flutter 跨 iOS/Android/桌面五端编译，体验顺滑；支持自定义 OpenAI 兼容 Endpoint 列表与快速切换、MCP 协议、工作区文件与上下文管理。
   - **局限**：原生概念模型是“供应商 -> 模型”，缺乏“VPS 节点 IP / 在线延迟 / Cookie 健康度”一级实体，也未集成远程桌面接管窗口。
2. **[`CherryHQ/cherry-studio-app`](https://github.com/CherryHQ/cherry-studio-app)（React Native 生态最强竞争者）**
   - **亮点**：原生对齐 Cherry Studio 桌面端配置（支持扫码/配对同步）、MCP 工具完善、自定义 Agent 与文件库管理体验成熟。
   - **局限**：由于依赖原生富文本/Markdown 渲染模块（如 `react-native-enriched-markdown`），无法直接用 Expo Go 调试，必须维护原生构建管线；同样缺少 VPS 运维与 WebRTC 模块。
3. **[`rikkahub/rikkahub`](https://github.com/rikkahub/rikkahub)（纯 Android 极客用户的最优选）**
   - **亮点**：Material You 原生质感、消息树分支、MCP 支持以及极具创意的本地 `proot` Linux Agent 工作区。
   - **局限**：Kotlin / Jetpack Compose 原生绑定 Android，**无法覆盖 iOS 用户**。
4. **[`lobehub/lobe-chat`](https://github.com/lobehub/lobe-chat)（零安装成本的自托管云端工作台）**
   - **亮点**：如果用户部署一套中心控制面 + MinIO/R2，LobeChat 的 PWA 在手机浏览器添加到主屏幕后即可获得顶级 UI、多端同步历史、MCP 插件与 S3 文件上传。
   - **局限**：受限于 PWA 沙箱，无法实现 iOS 后台长连推送保活、原生相册/系统分享直传大文件至指定 VPS 目录、以及顺滑的触控 WebRTC 远程操控。
5. **[`lollipopkit/flutter_server_box`](https://github.com/lollipopkit/flutter_server_box)（多 VPS 双向文件与容器操控的绝佳拍档）**
   - **亮点**：Flutter + Rust 架构已经用工程实践证明——**Flutter 完全有能力在手机端同时承接多台 VPS 的实时心跳监控、Docker 容器重启、SSH/Mosh 终端以及 SFTP 双向文件浏览与编辑**。

### 3.3 能力缺口分析（Gap Analysis）与“复用 / Fork vs. 自研”建议

#### 为什么现有任意一款开源 App 都无法单独满足本方案？

对照用户的核心诉求，现有开源客户端存在 **4 处结构性缺口**：
1. **缺少“VPS 节点 × 账号身份”1 对 1 实体模型**：现有 AI 客户端只认 `API Base URL + API Key`，无法直观呈现“哪台 VPS 在线 / 出口 IP 与地区 / `hatch_sess` 或 `__Secure-1PSIDTS` 是否即将过期 / 今日保活心跳是否完成”。
2. **缺少“实时秒切”的多节点本地缓存与多路复用架构**：手机端在多个 VPS 间切换账号时，需要本地 SQLite 毫秒级秒开历史会话 + 后台并发维护各 VPS 的 WebSocket 状态通道，而不是每次切号重新拉全量接口。
3. **缺少手机 ↔ VPS 工作区（及 Muse Hatch 沙箱）的双向文件/剪贴板通道**：常规聊天客户端只能把图片/文件塞进单次 LLM Prompt，无法把手机剪贴板文本、大文件直接投递到目标 VPS 的共享目录，或把 VPS 容器/Muse 产出的文件一键拉回手机。
4. **缺少内嵌实时可视化接管（WebRTC / noVNC / ws-scrcpy）面板**：当需要操作**“其他 Web/手机 App”**，或 Meta Muse / Google Gemini 触发登录过期、二次验证（2FA）与人机核验时，用户需要直接在同一个 App 内一键切入对应 VPS 的实时交互画面完成人工操作，操作完秒回聊天页。

#### 开源协议（License）对 Fork 与自研的约束

- **仅限个人/内部自用**：`kelivo`、`cherry-studio-app`、`rikkahub`、`flutter_server_box` 均为 **AGPL-3.0**，`chatbox`、`conduit` 为 **GPL-3.0**。个人自编译装在自己手机上完全合法免费，无须公开代码。
- **若未来计划闭源分发或商业化**：AGPL-3.0 / GPL-3.0 的强传染性要求衍生产品必须以相同协议开源（且 `lobe-chat` 限制商业衍生）。此时**严禁直接 Fork 上述强 Copyleft 仓库闭源打包**，而应选择 **MIT 协议后端组件**（`muse-cli`、`muse-bot`、`Muse-Chat-MCP`、`CLIProxyAPI`、`one-api`）+ **从零干净编写的 Flutter 移动端外壳**。

#### 分阶段复用 vs. 自研落地建议

| 阶段 | 策略定位 | 具体组合方案 | 投入与收益 |
| :--- | :--- | :--- | :--- |
| **Phase 0（周末零代码验证）** | **100% 现成开源组合** | • **VPS 侧**：每节点部署独立 `nikships/muse-cli` / `duclm1x1/Muse-Chat-MCP` + `Nativu5/Gemini-FastAPI`（内嵌 `HanaokaYuzu/Gemini-API`）<br>• **手机聊天侧**：安装 [`Chevey339/kelivo`](https://github.com/Chevey339/kelivo)（或自托管 [`lobehub/lobe-chat`](https://github.com/lobehub/lobe-chat) PWA），将每台 VPS 的桥接端点配置为独立 Provider/模型实现手动切号<br>• **手机文件与运维侧**：安装 [`lollipopkit/flutter_server_box`](https://github.com/lollipopkit/flutter_server_box) 进行多 VPS SFTP 双向传文件、Docker 重启与状态监控 | **0 行客户端代码**，1–2 天即可跑通多 VPS 隔离聊天与传文件，验证实际养号与网络延迟体验 |
| **Phase 1（统一控制中枢 MVP）** | **干净自研 Flutter 客户端（或个人自用 Fork `kelivo`）** | 以 **Flutter (Dart + Riverpod + Drift/SQLite)** 构建统一移动端 App，首屏为“VPS 节点 × 账号卡片”实时切换栏，内置流式 AI 对话页、VPS 工作区文件/剪贴板双向快传抽屉、以及 Cookie/会话健康告警中心 | 彻底消灭在多个 App 之间来回切换的割裂感，支持 iOS/Android 单代码库同步发布 |
| **Phase 2（全品类 App 通用接管）** | **在统一 Flutter 客户端内嵌实时可视化流** | 集成 `flutter_webrtc` / 内嵌远程桌面视图，把“无结构化 API 的其他 Web 应用 / Android-in-Docker 应用”以及“人工登录/验证接管”全部收口到同一账号卡片的第二个 Tab | 真正实现“聊天 RPC + 通用 Web 容器 + 通用 Android 容器”三层通吃 |

---

## 第四部分：给总体架构师（`@architect`）的复用清单与约束交接

为了便于总体架构设计直接衔接本调研成果，以下汇总可直接纳入系统各层的已核验仓库清单与硬性约束：

1. **Tier 1 结构化对话与文件适配器（部署在每台 VPS 的 `Node-Agent` 内）**：
   - **Meta Muse 适配器**：优先基于 [**nikships/muse-cli**](https://github.com/nikships/muse-cli)（Python, MIT）或 [**OpenSWE/muse-bot**](https://github.com/OpenSWE/muse-bot)（TypeScript, MIT）的 Noise-XX 直连协议实现低内存常驻聊天与 `sandbox://workspace/` 文件收发；同时参考 `OpenSWE/muse-bot` 的 Chrome 9222 调试口自动提取 `hatch_sess` 机制，并将 [**duclm1x1/Muse-Chat-MCP**](https://github.com/duclm1x1/Muse-Chat-MCP)（Node.js + Playwright, MIT）作为浏览器驱动兜底方案。
   - **Google Gemini 适配器**：网页账号优先采用 [**HanaokaYuzu/Gemini-API**](https://github.com/HanaokaYuzu/Gemini-API) + [**Nativu5/Gemini-FastAPI**](https://github.com/Nativu5/Gemini-FastAPI) 实现 `__Secure-1PSIDTS` 后台自动刷新、文件/图片上传与 OpenAI 兼容流式输出；CLI OAuth 账号或 Muse Code 订阅可选用 [**router-for-me/CLIProxyAPI**](https://github.com/router-for-me/CLIProxyAPI)（Go, MIT）或 [**gzzhongqi/geminicli2api**](https://github.com/gzzhongqi/geminicli2api)。
2. **多账号路由铁律**：
   - 架构必须坚持 **1 Account = 1 VPS Egress IP = 1 Isolated Profile/Adapter**，绝不在控制面开启跨账号 Round-Robin 或自动 Failover。
   - 若 Phase 0 使用 [**QuantumNous/new-api**](https://github.com/QuantumNous/new-api) 或 [**songquanpeng/one-api**](https://github.com/songquanpeng/one-api) 做目录聚合，必须按“单 VPS 单 Channel + 独立唯一模型别名 + 禁用重试切换”配置。
3. **移动端技术栈建议**：
   - **强烈推荐 Flutter**（跨 iOS/Android 一致性、原生 WebRTC/WebSocket/SQLite 性能以及已被 `kelivo`、`conduit` 和 `flutter_server_box` 验证的 AI 聊天 + 多 VPS 运维双重生态实力）。
   - Phase 0 推荐组合为 [**Chevey339/kelivo**](https://github.com/Chevey339/kelivo)（或 [**lobehub/lobe-chat**](https://github.com/lobehub/lobe-chat) PWA）+ [**lollipopkit/flutter_server_box**](https://github.com/lollipopkit/flutter_server_box)。
