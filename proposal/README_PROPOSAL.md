# 多 VPS 隔离账号中枢与移动端统一交互平台 — 产品与技术架构设计方案

> **方案定位**：面向个人或小团队持有多个高价值 AI 与应用账号（**Meta Muse 个人代理**、**Google Gemini**、以及其他 **Web / 原生移动 App**），构建一套基于**多台 Linux VPS 物理级 1 对 1 隔离**、支持**手机 App 亚秒级实时切号对话、双向文件/信息/剪贴板传输、远程实时画面接管、以及合规养号与保活**的端到端工程架构。  
> **生态核验基础**：本方案所引用的全部 GitHub 开源仓库、协议机制、开源许可证及资源开销均源自前期两份联网实测调研报告：
> - [调研报告一：Meta Muse / Google Gemini 协议桥接、多账号路由与移动端客户端](./01_github_ai_bridges_and_clients.md)
> - [调研报告二：多 VPS 环境隔离、云端浏览器/安卓流化、组网传输与合规保活方案](./02_github_isolation_and_keepalive.md)

---

## 执行摘要（Executive Summary）

### 1. 业务目标与核心痛点
用户希望在手机端通过一个统一的 App，随时连接并管理分布在多台独立 Linux VPS 上的多个账号（首批覆盖多个 **Meta Muse** 与 **Google Gemini** 账号，并可扩展至任意其他 Web 或原生手机 App），实现：
1. **严格环境与 IP 隔离**：每个账号永久锁定在专属 VPS 节点与独立出口 IP，彻底杜绝串号与 IP 漂移风控。
2. **手机端丝滑实时交互**：秒级切换不同账号进行流式聊天、发送与接收图片/文档/代码、同步剪贴板。
3. **通用应用可扩展性**：不仅支持可结构化桥接的 AI 应用，还能以统一交互方式操控任意无 API 的 Web 应用与原生 Android 应用。
4. **合规养号与高可用保活**：长期维持稳定设备环境与会话健康，在登录态失效或触发人机验证时毫秒级告警并由用户本人在手机上实时接管。

### 2. 五大核心架构决策
| 决策维度 | 最终技术选型 | 核心理由 |
| :--- | :--- | :--- |
| **账号路由原则** | **严格 1:1 粘性固定（Sticky Pinning）**，严禁跨号轮询池化（Pooled Rotation） | Meta Muse（独立 Hatch VM 沙箱）与 Gemini 个人号均强有状态；混池或自动 Failover 会撕裂上下文并触发同 IP 连坐风控 |
| **网络安全拓扑** | **双层解耦组网**：后端节点间走 `Headscale` / `Tailscale`（或 `frp`）私网；手机 App 直连中心 `Caddy` HTTPS/WSS + mTLS/JWT 网关 | 彻底规避 iOS/Android 同一时刻仅允许 1 个系统 VPN 的冲突痛点；账号 VPS 零公网管理端口暴露；严禁开启跨节点 Exit Node |
| **应用扩展架构** | **三层可插拔适配引擎**：Tier 1 结构化 RPC/SSE 桥接（Muse Noise-XX + Gemini 异步引擎）+ Tier 2 通用 Web 容器（`Selkies`/`Neko`）+ Tier 3 云端 Android 容器（`ReDroid` + `ws-scrcpy`/`ya-webadb`） | 兼顾低配 VPS 极低内存常驻聊天，以及任意 Web/原生移动 App 的全品类无缝接管 |
| **移动端技术栈** | **Phase 0 现成组合**（`kelivo` + `flutter_server_box`）；**Phase 1–2 干净自研 Flutter App**（Riverpod + Drift SQLite + Multiplexed WSS + WebRTC） | 跨 iOS/Android 单代码库原生性能，天然适配 WebRTC/SFTP/SQLite 秒切，且完全规避 AGPL-3.0 传染性 |
| **合规保活红线** | **恒定持久化环境 + 真实价值个人 AI 抖动日程 + 人工可视化接管（Human-in-the-Loop）** | 严格**零 CAPTCHA 自动打码/绕过、零虚假社媒刷量**；一切登录、2FA 与人机校验立即熔断暂停并推送 Deep-Link 交由本人操作 |

---

## 第一部分：GitHub 开源生态调研全景与能力缺口分析

### 1.1 已核验开源项目分类全景表

以下清单仅收录经联网核验真实存在、可直接复用或借鉴的 GitHub 仓库：

| 生态分类 | 开源仓库（可点击直达） | 技术栈 / 协议 | 核心能力定位 | 本方案采纳策略 |
| :--- | :--- | :--- | :--- | :--- |
| **Meta Muse（`muse.ai` Hatch VM）** | [nikships/muse-cli](https://github.com/nikships/muse-cli) | Python / **MIT** | 直连 `wss://hatch.metaaivm.com/v1/noise`（Noise-XX + Protobuf），支持流式对话、`sandbox://workspace/` 文件收发、Goals/Feed | **核心复用（Tier 1 主引擎）**：内存仅 50–120MB，适合封装进 `Node-Agent` |
| **Meta Muse（`muse.ai` Hatch VM）** | [OpenSWE/muse-bot](https://github.com/OpenSWE/muse-bot) | TypeScript / **MIT** | `muse-cli` 的 TS 移植版，支持连接 Chrome 9222 调试口自动导出 `hatch_sess` Cookie（`mode 600`） | **核心借鉴**：复用其免手工抠 Cookie 的自动导出续期链路 |
| **Meta Muse（`muse.ai` Hatch VM）** | [duclm1x1/Muse-Chat-MCP](https://github.com/duclm1x1/Muse-Chat-MCP) | Node.js + Playwright / **MIT** | 持久化 Chromium Profile 驱动，对外提供 OpenAI `/v1/chat/completions` 与 MCP 工具 | **热备兜底 + Phase 0**：上游协议变更时无缝降级至浏览器驱动 |
| **Meta Muse（`muse.ai` Hatch VM）** | [kleprevost/muse-mcp](https://github.com/kleprevost/muse-mcp)、[minhquan130599/MuseAI-API](https://github.com/minhquan130599/MuseAI-API)、[www222fff/muse2api](https://github.com/www222fff/muse2api) | Python / Async | 分别提供本地 `stdio` MCP、原生 OTP/音视频下载协议参考、以及文生图/视频反代 | **协议参考**：借鉴 OTP 与富媒体下载逻辑；**严禁**使用 `muse2api` 默认多号轮询池 |
| **Meta Muse Code（编码订阅边界）** | [Wraient/muse-cc](https://github.com/Wraient/muse-cc)、[danny-hines/muse-code-bridge](https://github.com/danny-hines/muse-code-bridge) | Go / MCP | 面向 **Muse Code（`muse-spark`）编程订阅** 的本地反代与代码审查桥接 | **业务边界隔离**：不用于 Hatch 个人代理；若有代码订阅可挂载为独立子通道 |
| **Google Gemini 网页/CLI 桥接** | [HanaokaYuzu/Gemini-API](https://github.com/HanaokaYuzu/Gemini-API)（**AGPL-3.0**）+ [Nativu5/Gemini-FastAPI](https://github.com/Nativu5/Gemini-FastAPI)（无显式 LICENSE / 研究免责） | Python (`asyncio` / FastAPI) | 网页 Cookie（`__Secure-1PSID`）认证、**后台自动刷新 `__Secure-1PSIDTS`**、多文件/图片上传、OpenAI 兼容接口 | **个人自托管主力（Tier 1）**：零浏览器常驻开销，1 VPS 绑定 1 Google 号；商用场景须改用官方 API 或标准 Playwright 适配 |
| **Google Gemini 兜底与 OAuth** | [Amm1rr/WebAI-to-API](https://github.com/Amm1rr/WebAI-to-API)、[gzzhongqi/geminicli2api](https://github.com/gzzhongqi/geminicli2api) | Python / Docker | WebAPI + Playwright 双运行时兜底；以及基于官方 Gemini CLI OAuth 的 API 代理 | **补充引擎**：Cookie 接口受限时切换 Playwright；编程号可选 CLI OAuth |
| **多账号路由与代理网关** | [router-for-me/CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI)、[songquanpeng/one-api](https://github.com/songquanpeng/one-api)、[QuantumNous/new-api](https://github.com/QuantumNous/new-api)、[decolua/9router](https://github.com/decolua/9router) | Go (MIT / AGPL-3.0) / Node.js (MIT) | OAuth 托管（支持 `session-affinity` 与单号 `proxy-url`）或统一 OpenAI 目录分发 | **严格约束使用**：Phase 0 仅用 `one-api`/`new-api` 做“单渠道单唯一模型别名+禁用重试”；淘汰 `9router` 的自动跨号降级池 |
| **隔离浏览器流化（Tier 2）** | [linuxserver/docker-chromium](https://github.com/linuxserver/docker-chromium)（**GPL-3.0**，底层 [selkies-project/selkies](https://github.com/selkies-project/selkies)）、[m1k1o/neko](https://github.com/m1k1o/neko)（**Apache-2.0**）、[jlesage/docker-firefox](https://github.com/jlesage/docker-firefox)（[novnc/noVNC](https://github.com/novnc/noVNC)） | Docker + Selkies / WebRTC / VNC | 持久化隔离浏览器容器与手机触控远程流化；支持双向剪贴板与文件传输 | **核心嵌入**：2C4G 主力优先 `docker-chromium`（纯 HTTPS 穿透稳）或 `neko` v3（触控最优且 Apache-2.0 商用友好）；1C2G 兜底用 `docker-firefox` |
| **可编程浏览器运行时** | [microsoft/playwright](https://github.com/microsoft/playwright)（**Apache-2.0**）、[steel-dev/steel-browser](https://github.com/steel-dev/steel-browser)（**Apache-2.0**）、[browserless/browserless](https://github.com/browserless/browserless)（**SSPL-1.0 / 商业双许可**） | Node.js / Python / Docker | 官方标准浏览器自动化驱动与 AI Agent 浏览器沙箱（带 CDP 9223 实时观察） | **Tier 1 通用兜底**：统一采用官方 `playwright` 与 `steel-browser`；[Kaliiiiiiiiii-Vinyzu/patchright](https://github.com/Kaliiiiiiiiii-Vinyzu/patchright)、[daijro/camoufox](https://github.com/daijro/camoufox)、[CloakHQ/CloakBrowser-Manager](https://github.com/CloakHQ/CloakBrowser-Manager) 因主打反检测/反机器人绕过定位，**合规不采纳** |
| **云端原生 Android（Tier 3）** | [remote-android/redroid-doc](https://github.com/remote-android/redroid-doc)（[redroid-modules](https://github.com/remote-android/redroid-modules)）+ [NetrisTV/ws-scrcpy](https://github.com/NetrisTV/ws-scrcpy) / [yume-chan/ya-webadb](https://github.com/yume-chan/ya-webadb) | Android-in-Docker + MSE / WebCodecs | **无需 `/dev/kvm` 嵌套虚拟化**即可在 Linux VPS 运行完整 Android 并低延迟串流触控 | **核心嵌入（Tier 3）**：淘汰需 KVM 的 [budtmo/docker-android](https://github.com/budtmo/docker-android) 与 [google/android-cuttlefish](https://github.com/google/android-cuttlefish) |
| **多 VPS 组网与文件/剪贴板** | [juanfont/headscale](https://github.com/juanfont/headscale)（BSD-3）、[tailscale/tailscale](https://github.com/tailscale/tailscale)（BSD-3）、[fatedier/frp](https://github.com/fatedier/frp)（Apache-2.0）、[caddyserver/caddy](https://github.com/caddyserver/caddy)（Apache-2.0）、[tus/tusd](https://github.com/tus/tusd)（MIT）、[sigoden/dufs](https://github.com/sigoden/dufs)（MIT/Apache-2.0）、[gtsteffaniak/filebrowser](https://github.com/gtsteffaniak/filebrowser)、[minio/minio](https://github.com/minio/minio)（**AGPL-3.0**）、[Sathvik-Rao/ClipCascade](https://github.com/Sathvik-Rao/ClipCascade) | Go / Rust / Docker | 私网 Mesh、反向隧道、HTTPS/mTLS 网关、断点续传上传、WebDAV、S3 离线中转与剪贴板同步 | **核心基础设施**：后端 `headscale`/`frp` + 边缘 `caddy` + 文件 `tusd`/`dufs`/`minio`（注：原 `filebrowser/filebrowser` 已归档；商用分发须替换 AGPL `minio`） |
| **监控看门狗与实时推送** | [louislam/uptime-kuma](https://github.com/louislam/uptime-kuma)（MIT）、[healthchecks/healthchecks](https://github.com/healthchecks/healthchecks)（BSD-3）、[caronc/apprise](https://github.com/caronc/apprise)（BSD-2）、[Finb/Bark](https://github.com/Finb/Bark)（[bark-server](https://github.com/Finb/bark-server)）、[binwiederhier/ntfy](https://github.com/binwiederhier/ntfy)（Apache-2.0/GPL-2.0） | Node.js / Python / Go / Swift | 节点健康与死手开关监控，毫秒级 APNs/WebSocket 推送及通知栏交互按钮 Deep-Link | **核心运维闭环**：触发登录/2FA 挑战时 3 秒内推送至手机并一键拉起接管画面 |
| **移动端开源参考客户端** | [Chevey339/kelivo](https://github.com/Chevey339/kelivo)（Flutter, AGPL-3.0）、[CherryHQ/cherry-studio-app](https://github.com/CherryHQ/cherry-studio-app)（RN, AGPL-3.0）、[rikkahub/rikkahub](https://github.com/rikkahub/rikkahub)（Kotlin, AGPL-3.0）、[lobehub/lobe-chat](https://github.com/lobehub/lobe-chat)（现更名 [lobehub/lobehub](https://github.com/lobehub/lobehub)，PWA, LobeHub Community License）、[cogwheel0/conduit](https://github.com/cogwheel0/conduit)（Flutter, GPL-3.0）、[lollipopkit/flutter_server_box](https://github.com/lollipopkit/flutter_server_box)（Flutter+Rust, AGPL-3.0） | Flutter / RN / Kotlin / Next.js | 分别代表移动端 AI 流式对话（MCP、多模型）与多 VPS 运维（SFTP、Docker、监控）的最佳实践 | **Phase 0 组合直接使用**（`kelivo` + `flutter_server_box`）；**Phase 1–2 自研吸收其交互范式** |

### 1.2 能力缺口分析（Gap Analysis）：为何必须构建“混合统一中枢”？

虽然上述开源积木在各自垂直领域已经非常成熟，但**没有任何单一开源项目能端到端满足本需求**，核心存在 4 处结构性缺口：

1. **缺乏“账号身份 × 独立 VPS 节点”的一级实体绑定**：现有 AI 客户端（`kelivo`、`cherry-studio-app`、`lobe-chat`）只理解“API Base URL + 模型列表”，无法呈现每个账号背后的 VPS 固定 IP、地区、CPU/RAM 负载、`hatch_sess`/`__Secure-1PSIDTS` 存活倒计时以及今日保活状态。
2. **主流多账号网关的“池化基因”与个人养号根本冲突**：`9router`、`muse2api` 与默认配置下的 `one-api`/`CLIProxyAPI` 都鼓励跨账号 Round-Robin 与自动 Failover，直接照搬会导致 Muse 个人沙箱上下文断裂与多账号同 IP 串号风险。
3. **聊天流、VPS 文件工作区与剪贴板割裂**：AI 聊天 App 无法像 `flutter_server_box` 那样直接向指定 VPS 的挂载卷断点续传大文件或拉取容器产物，而运维 App 又没有流式 AI 对话与 Muse 富媒体卡片渲染。
4. **缺少同 App 内无缝“聊天 ↔ 实时可视化画面”切换与人工接管**：遇到非结构化 Web/Android 应用，或 Muse/Gemini 弹出登录/2FA 挑战时，用户被迫在聊天 App、VPN 工具、浏览器书签之间来回跳转，割裂感极强。

### 1.3 精准复用 vs. 自研清单（Build-vs-Reuse BOM）

为了用最小工程投入换取最高稳定性，并清晰划定个人自托管与未来商业化之间的开源协议边界，明确划分组件归属：

- **独立容器/进程复用（开源基础设施层，~70% 工作量）**：
  - 协议与自动化内核：`nikships/muse-cli`（MIT）、`OpenSWE/muse-bot`（MIT 思路）、`duclm1x1/Muse-Chat-MCP`（MIT）、`microsoft/playwright`（Apache-2.0）、`steel-dev/steel-browser`（Apache-2.0）；个人自托管 Gemini 网页号采用独立进程部署 `HanaokaYuzu/Gemini-API`（AGPL-3.0）+ `Nativu5/Gemini-FastAPI`（无显式 LICENSE，仅个人研究自用）。
  - 隔离流化容器：`linuxserver/docker-chromium`（GPL-3.0，Selkies）、`m1k1o/neko`（Apache-2.0）、`jlesage/docker-firefox`、`remote-android/redroid-doc` + `NetrisTV/ws-scrcpy` / `yume-chan/ya-webadb`。
  - 网络、存储与告警：`juanfont/headscale`（BSD-3-Clause）、`fatedier/frp`（Apache-2.0）、`caddyserver/caddy`（Apache-2.0）、`tus/tusd`（MIT）、`sigoden/dufs`（MIT/Apache-2.0）、`minio/minio`（AGPL-3.0，仅个人自托管可选）、`louislam/uptime-kuma`（MIT）、`healthchecks/healthchecks`（BSD-3-Clause）、`caronc/apprise`（BSD-2-Clause）、`Finb/Bark`、`binwiederhier/ntfy`（Apache-2.0/GPL-2.0）。
- **轻量自研胶水与统一产品层（核心差异化价值，~30% 工作量）**：
  1. **`Node-Agent`（Go 或 TypeScript 单守护进程）**：部署在每台 VPS 上，统一纳管本机单账号 Adapter、Profile 互斥锁、可视化容器按需启停、作用域剪贴板、文件监听与合规看门狗状态机。
  2. **`Control Plane`（轻量中心控制面，Go + PostgreSQL/SQLite）**：维护 `Account ↔ VPS` 强绑定表、多路复用 WSS 路由与 mTLS/JWT 鉴权、签发短时 WebRTC/Selkies 接管令牌、分发推送告警。
  3. **`Unified Mobile Hub`（干净自研 Flutter App）**：实现亚秒级切号 UI、原生流式聊天、内嵌 WebRTC/WebCodecs 实时画面、断点续传文件抽屉与一键人工接管。

---

## 第二部分：端到端系统总体架构

### 2.1 全链路系统拓扑图（Control Plane + Multi-VPS Mesh + Per-VPS Data Plane）

系统严格拆分为 **移动端交互层**、**中心控制面与边缘网关**、**多 VPS 加密管理私网** 以及 **每台 VPS 独立自治的数据面（`Node-Agent`）** 四层：

```mermaid
flowchart TB
    subgraph Mobile["移动端统一中枢 (Flutter App - iOS / Android)"]
        UI_Switch["亚秒级账号切换栏 (Drift SQLite 本地缓存)"]
        UI_Chat["Tab 1: 流式对话与富媒体卡片"]
        UI_Live["Tab 2: WebRTC / Selkies / WebCodecs 实时画面"]
        UI_Files["Tab 3: 双向文件传输与作用域剪贴板"]
        Push_Client["推送接收 (Bark APNs / ntfy Deep-Link)"]
    end

    subgraph Edge["中心控制面与安全网关 (1 台稳定中转 VPS)"]
        Caddy["Caddy 边缘网关 (HTTPS / WSS / mTLS + JWT)"]
        CP_Core["Control Plane 核心 (Account-VPS 1:1 绑定表 / WSS 多路复用)"]
        Watch_Hub["可观测与告警中心 (Uptime Kuma + Healthchecks + Apprise)"]
        S3_Relay["MinIO 离线大文件中转桶 (可选按需启用)"]
        Mesh_Ctrl["私网控制面 (Headscale 或 frps 服务端)"]
    end

    subgraph VPS1["VPS-01 美国节点 (独立固定出口 IP-1)"]
        NA1["Node-Agent-01 (单账号守护进程)"]
        T1_Muse["Tier 1: Muse Noise-XX 适配器 + Profile 卷"]
        T2_Web1["Tier 2: 按需唤醒 Chromium Selkies 容器"]
    end

    subgraph VPS2["VPS-02 日本节点 (独立固定出口 IP-2)"]
        NA2["Node-Agent-02 (单账号守护进程)"]
        T1_Gem["Tier 1: Gemini-API / FastAPI + Cookie 卷"]
        T2_Web2["Tier 2: 常驻 Neko WebRTC 容器"]
    end

    subgraph VPS3["VPS-03 欧洲节点 (独立固定出口 IP-3)"]
        NA3["Node-Agent-03 (单账号守护进程)"]
        T2_Any["Tier 2: 通用 Web App 容器 (Selkies / Neko)"]
    end

    subgraph VPS4["VPS-04 新加坡 ARM64 节点 (独立固定出口 IP-4)"]
        NA4["Node-Agent-04 (单账号守护进程)"]
        T3_And["Tier 3: ReDroid 原生 Android + ya-webadb 中继"]
    end

    Ext1(["Meta Muse 云端 Hatch VM"])
    Ext2(["Google Gemini 服务"])
    Ext3(["任意第三方 Web 应用"])
    Ext4(["任意原生移动端 App 服务"])

    Mobile <-->|"单一加密通道 (HTTPS/WSS + mTLS, 不占手机 VPN 槽)"| Caddy
    Watch_Hub -->|"告警 Deep-Link 推送"| Push_Client
    Caddy <--> CP_Core
    CP_Core <--> S3_Relay
    CP_Core <--> Watch_Hub
    CP_Core <-->|"私网 Mesh / 反向隧道 (零公网管理端口)"| Mesh_Ctrl

    Mesh_Ctrl <--> NA1
    Mesh_Ctrl <--> NA2
    Mesh_Ctrl <--> NA3
    Mesh_Ctrl <--> NA4

    NA1 --- T1_Muse
    NA1 --- T2_Web1
    NA2 --- T1_Gem
    NA2 --- T2_Web2
    NA3 --- T2_Any
    NA4 --- T3_And

    T1_Muse -->|"原生本机公网网卡直出 IP-1"| Ext1
    T1_Gem -->|"原生本机公网网卡直出 IP-2"| Ext2
    T2_Any -->|"原生本机公网网卡直出 IP-3"| Ext3
    T3_And -->|"原生本机公网网卡直出 IP-4"| Ext4
```

### 2.2 双层安全组网与严格出口 IP 隔离设计

移动端多 VPS 管理存在一个极易被忽视的工程陷阱：**iOS 与 Android 操作系统在同一时刻只允许激活 1 个系统级 VPN Profile**。如果用户手机日常已经运行了网络加速/代理软件，强制要求手机常驻 Tailscale VPN 客户端会导致系统级冲突甚至断网。

本架构采用 **“南北向 HTTPS/mTLS + 东西向私网 Mesh” 双层解耦方案** 彻底解决该痛点：

```mermaid
flowchart LR
    subgraph ClientPlane["南北向接入层 (不占用手机系统 VPN 槽位)"]
        Phone["手机 Flutter App"] -->|"HTTPS / WSS + 设备 mTLS 证书 + 短期 JWT"| GW["中心 Caddy 网关"]
    end

    subgraph ControlMesh["东西向私网控制平面 (严禁开启 Exit Node)"]
        GW -->|"仅传输指令 / Chat 增量 / 文件流 / WebRTC 信令"| Mesh["Headscale WireGuard Mesh 或 frp 反向隧道"]
        Mesh -->|"内网 100.64.0.11 (无公网入站端口)"| NodeA["VPS-A Node-Agent"]
        Mesh -->|"内网 100.64.0.12 (无公网入站端口)"| NodeB["VPS-B Node-Agent"]
    end

    subgraph EgressPlane["严格 1 对 1 业务出站隔离层 (绝不混跑)"]
        NodeA -->|"eth0 默认路由直出固定公网 IP-A"| PlatA["Muse 账号 A"]
        NodeB -->|"eth0 默认路由直出固定公网 IP-B"| PlatB["Gemini 账号 B"]
    end
```

**四条不可妥协的网络与安全红线**：
1. **账号 VPS 零公网管理端口暴露**：所有账号 VPS 宿主机防火墙（`ufw` / `nftables`）默认拒绝全部入站连接（仅允许通过 `Headscale` 内网网卡 `tailscale0` 或 `frpc` 主动外连中心 `frps`），彻底杜绝扫描、爆破与未授权访问。
2. **严禁开启 Tailscale/WireGuard Exit Node**：私网隧道仅承载 `Control Plane ↔ Node-Agent` 的管理、对话转发、文件流与画面信令；每台 VPS 发往 `muse.ai`、`gemini.google.com` 或其他第三方平台的全部业务流量，**100% 强制走该 VPS 自身公网默认网关与独立固定 IP**。
3. **凭证“不出 VPS”原则**：`hatch_sess`、`__Secure-1PSID`、`user-data-dir` 浏览器数据库和 Android `/data` 分区**永久只驻留在对应账号 VPS 本地加密卷中**（文件权限 `0600`）。中心 Control Plane 仅存储节点元数据（别名、地区、状态、隧道内网 IP），即使控制面被攻破也无法批量窃取账号会话 Cookie。
4. **Sticky Pinning 硬约束（杜绝 Pooled Rotation）**：Control Plane 路由表以 `(account_id -> node_id)` 强主键映射，代码层**物理移除任何跨节点自动 Failover 或 Round-Robin 逻辑**。若 `VPS-02` 离线或登录失效，系统只向用户明确报错并推送接管指令，绝不悄悄把请求转发到 `VPS-01`。

### 2.3 Control Plane 与 Per-VPS `Node-Agent` 职责与接口契约

| 组件层级 | 推荐实现技术 | 核心职责 | 关键内部协议 / 接口契约 |
| :--- | :--- | :--- | :--- |
| **Control Plane（中心控制面）** | Go（单二进制，~40MB RAM）+ PostgreSQL/SQLite + `caddyserver/caddy` | 1. 节点注册、心跳延迟与硬件指标汇聚<br>2. 手机单条 WSS 长连按 `account_id` 多路复用路由至对应 `Node-Agent`<br>3. 签发 5 分钟短期 Token 代理 WebRTC/Selkies/ws-scrcpy 信令与文件流<br>4. 调度 `caronc/apprise` 推送告警，按需协调 `minio/minio` 离线中转 | • `WSS /v1/mobile/mux`：多路复用聊天与状态帧<br>• `POST /v1/accounts/{id}/takeover-token`：签发一次性接管令牌<br>• `ANY /v1/proxy/{node_id}/tus/*`：断点续传文件反代<br>• `ANY /v1/proxy/{node_id}/live/*`：可视化画面 WSS/WebRTC 反代 |
| **`Node-Agent`（单 VPS 守护进程）** | Go 或 TypeScript（推荐 Go 主控 + Python/Node 轻量 Worker 子进程，总控内存 <50MB） | 1. 统一托管本机单账号的 Tier 1/2/3 `AppAdapter`<br>2. 维护持久化 Profile 卷与 **Profile 互斥锁**（防止无头脚本与可视化浏览器同时写入损坏 SQLite）<br>3. 管控 Docker 容器按需启动/空闲休眠<br>4. 托管本机 `tus/tusd` + `sigoden/dufs` 工作区文件与作用域剪贴板<br>5. 运行合规看门狗状态机并上报 `healthchecks` 心跳 | • `WS /agent/stream`：与 Control Plane 维持持久反向/内网长连<br>• `RPC adapter.send / adapter.health`<br>• `RPC container.wake / container.sleep`<br>• `RPC clipboard.push / clipboard.pull`<br>• `HTTP /files/tus` & `WebDAV /files/dav` |

---

## 第三部分：三层可插拔应用适配引擎（Pluggable 3-Tier App Adapter）

为了确保架构**今天完美服务于 Meta Muse 和 Google Gemini，明天零架构改造即可扩展到任意 Web 应用或原生手机 App**，每台 VPS 上的 `Node-Agent` 统一面向抽象的 `AppAdapter` 接口编程，按应用的协议开放程度自动分级落地为 **Tier 1 / Tier 2 / Tier 3**：

```mermaid
flowchart TB
    NA["Per-VPS Node-Agent 统一接口层 (Chat / File / Health / LiveView)"]
    NA --> Lock["Profile 持久化卷与互斥锁 (/data/profiles/account_id)"]

    subgraph T1["Tier 1: 结构化对话与文件 RPC 适配器 (低内存主力)"]
        MuseAdp["Muse 适配器 (主: Noise-XX WS / 备: Muse-Chat-MCP)"]
        GemAdp["Gemini 适配器 (主: Gemini-API + FastAPI / 备: Playwright)"]
        GenAI["其他 AI Web 适配器 (Playwright / Steel-Browser 转 OpenAI SSE)"]
    end

    subgraph T2["Tier 2: 通用 Web 应用容器 (任意 Web 与人工接管)"]
        Selkies["linuxserver/docker-chromium (Selkies HTTPS 单端口)"]
        Neko["m1k1o/neko v3 (低延迟 WebRTC 触控)"]
        LowFF["jlesage/docker-firefox (1C2G 按需 noVNC 兜底)"]
    end

    subgraph T3["Tier 3: 通用原生 Android 容器 (纯移动端 App)"]
        Redroid["remote-android/redroid-doc (无 KVM 依赖, ARM64 优先)"]
        StreamAnd["NetrisTV/ws-scrcpy 或 yume-chan/ya-webadb (WebCodecs)"]
    end

    NA --> T1
    NA --> T2
    NA --> T3
    T1 -.->|"共享持久化 Cookie / Profile"| Lock
    T2 -.->|"登录过期 / 2FA 唤醒接管"| Lock
    Redroid --- StreamAnd
```

### 3.1 Tier 1：结构化聊天与文件 RPC 适配器（面向 Muse、Gemini 及主流 AI Web）

Tier 1 追求**极低内存占用（1C2G/2C4G 可 7×24 常驻）与原生手机聊天气泡体验**，所有底层异构协议在 `Node-Agent` 内部归一化为统一的 `ChatEvent`（增量文本、富媒体图片/文件卡片、工具进度、状态错误）：

#### 1. Meta Muse（`muse.ai` Hatch VM）双引擎适配器
- **主通道（直连协议引擎）**：基于 [nikships/muse-cli](https://github.com/nikships/muse-cli)（Python, MIT）或 [OpenSWE/muse-bot](https://github.com/OpenSWE/muse-bot)（TypeScript, MIT）封装，直连 `wss://hatch.metaaivm.com/v1/noise`（`Noise_XX_25519_AESGCM_SHA256` + Protobuf）。
  - **资源优势**：无常驻浏览器，单节点内存仅 **50–120MB**，支持原生 `chat.stream`（`delta.text_append` / `delta.message_done`）、`delta.presentation`（自动解析并下载 `data.images[]`、`data.file`）、以及 `sandbox://workspace/` 文件上传与 Goals/Feed 状态读写。
  - **Cookie 自动抽取与无感续期**：借鉴 `OpenSWE/muse-bot` 机制，当用户在 Tier 2 持久化 Chromium 中完成人工登录后，`Node-Agent` 自动通过本机 `127.0.0.1:9222` CDP 接口提取 `httpOnly` 的 `hatch_sess` 等会话凭证，以 `chmod 600` 写入本地安全配置，随后关闭可视化浏览器释放内存，由直连守护进程无缝接管日常聊天。
- **兜底通道（协议抗变更降级）**：若 Meta 上游临时升级 Protobuf/Noise 握手导致直连报错，`Node-Agent` 可按配置一键切换至 [duclm1x1/Muse-Chat-MCP](https://github.com/duclm1x1/Muse-Chat-MCP)（Node.js + Playwright, MIT）或基于官方标准 [microsoft/playwright](https://github.com/microsoft/playwright)（Apache-2.0）驱动同一份持久化 Chromium Profile 维持服务可用。
- **Muse Code 订阅扩展**：若某账号同时具备 **Muse Code（`muse-spark`）** 编程订阅，可在同一 VPS 内按需挂载 [Wraient/muse-cc](https://github.com/Wraient/muse-cc) 或 [danny-hines/muse-code-bridge](https://github.com/danny-hines/muse-code-bridge) 作为独立代码模型子路由，与 Hatch 个人代理严格区分职责。

#### 2. Google Gemini 适配器
- **网页个人号主通道**：采用 [HanaokaYuzu/Gemini-API](https://github.com/HanaokaYuzu/Gemini-API) 内核搭配 [Nativu5/Gemini-FastAPI](https://github.com/Nativu5/Gemini-FastAPI) 对外暴露标准 OpenAI/原生接口。
  - 原生内置 `__Secure-1PSIDTS` 后台定时轮转刷新与 `GEMINI_COOKIE_PATH` 持久化落盘，支持 `generate_content` 多图片/文档直接上传、ImageFx 生图与 Google Search Grounding，纯 Python 异步常驻内存 <100MB。
  - 当网页逆向接口临时异常时，可切换至 [Amm1rr/WebAI-to-API](https://github.com/Amm1rr/WebAI-to-API) 的 Playwright 浏览器运行时兜底；若 `__Secure-1PSID` 彻底过期，立即触发人工接管流程。
- **CLI OAuth 补充通道**：对于仅需高额度代码/文本推理的 Google 账号，可在独立 VPS 上运行单账号模式的 [router-for-me/CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI)（Go, MIT）或 [gzzhongqi/geminicli2api](https://github.com/gzzhongqi/geminicli2api)，关闭跨账号轮询。

#### 3. 通用 AI Web 应用扩展模板（Claude / ChatGPT / 其他 Web AI）
- 通过 `Node-Agent` 内置的标准化 Adapter 模板，利用官方标准 [microsoft/playwright](https://github.com/microsoft/playwright)（Apache-2.0）或 [steel-dev/steel-browser](https://github.com/steel-dev/steel-browser)（Apache-2.0，自带 CDP 9223 实时观察页）挂载持久化 `user-data-dir`，将目标网页的输入框、附件按钮与流式响应 DOM 映射为统一 OpenAI-SSE / MCP 契约；一旦触发登录或人机校验立即熔断并无缝移交 Tier 2 人工处理（严禁使用反机器人绕过类浏览器分叉）。

### 3.2 Tier 2：通用 Web 应用可视化容器（全能 Web 扩展与人工接管底座）

对于**没有结构化桥接需求的任意 Web 应用**（企业后台、邮箱、电商运营面板、内容工具、新型 AI 网站）以及 **Tier 1 账号的首次登录、2FA 二次验证、Cookie 续期与人机校验**，全部由 Tier 2 统一承接：

| 部署场景 | 推荐开源容器 | 传输与移动端体验 | 关键工程配置 |
| :--- | :--- | :--- | :--- |
| **主力推荐（最稳单端口穿透）** | [linuxserver/docker-chromium](https://github.com/linuxserver/docker-chromium)（底层 [selkies-project/selkies](https://github.com/selkies-project/selkies)） | **HTTPS / WebSockets + WebCodecs / WebRTC**；无需在防火墙暴露大段 UDP 端口，经 Caddy 反代极稳；自带侧边栏剪贴板与文件上传下载 | 强制 `shm_size: 1gb`（推荐 `2gb`）；宿主机持久化映射 `/config`；支持手机触控与虚拟键盘 |
| **极致低延迟交互（UDP 畅通节点）** | [m1k1o/neko](https://github.com/m1k1o/neko)（v3） | **原生 WebRTC**（延迟 <300ms）；v3 针对移动端优化了双指缩放、手势触控、音频同步与中文 IME 输入法 | 强制 `shm_size: 2gb`；需配置 ICE/TURN 或经 Tailscale 直连；挂载自定义 Chromium Profile 卷 |
| **1C2G 极限低配兜底** | [jlesage/docker-firefox](https://github.com/jlesage/docker-firefox)（[novnc/noVNC](https://github.com/novnc/noVNC)） | WebSocket VNC（空载仅 200–300MB RAM；默认关闭音频，支持通过 `WEB_AUDIO=1` 开启，1C2G 建议保持关闭以省 CPU 与带宽） | **严禁 24×7 常驻**；仅在收到人工接管指令时由 `Node-Agent` 按需启动，接管完成后自动停止并保留持久化配置卷 |

**Tier 1 与 Tier 2 协同的两大关键工程细节**：
1. **Profile 严格互斥锁（防数据库锁死/指纹冲突）**：同一个账号的 Tier 1 Playwright 脚本与 Tier 2 可视化 Chromium 共享同一 `/data/profiles/<account_id>` 目录，但**严禁同时双开写入**。`Node-Agent` 通过本地文件锁确保：要么 Tier 2 处于有头运行态并开启本地 CDP 端口供 Tier 1 附着；要么在唤醒 Tier 2 人工接管前，优雅暂停 Tier 1 的浏览器进程，待用户操作完毕、导出最新 Cookie 后再交还给低内存的 Tier 1 直连守护进程。
2. **空闲编码自动休眠**：绝大多数廉价 VPS 无物理 GPU（无 `/dev/dri`），软编码画面滚动会吃满 1 个以上 vCPU。当手机端离开 Tab 2 实时画面超过 30 秒，`Node-Agent` 自动暂停视频流编码推送（浏览器后台会话保持登录不断线），将 CPU 占用降回 <2%。

### 3.3 Tier 3：通用原生 Android 应用容器（面向纯移动端 App）

针对**仅提供手机 App 或 App 端功能显著强于网页端的应用**，在具备条件的 VPS 节点上无缝扩展 Tier 3 云手机容器：

- **容器运行时首选**：[remote-android/redroid-doc](https://github.com/remote-android/redroid-doc) + [remote-android/redroid-modules](https://github.com/remote-android/redroid-modules)。
  - **为何淘汰 `docker-android` 与 `Cuttlefish`**：[budtmo/docker-android](https://github.com/budtmo/docker-android) 与 [google/android-cuttlefish](https://github.com/google/android-cuttlefish) 强依赖宿主机 `/dev/kvm` 嵌套虚拟化，而 80% 以上高性价比云 VPS 默认禁用嵌套虚拟化。`ReDroid` 共享宿主机 Linux 内核（Android-in-Docker），**无需 KVM**，仅需加载 `binder_linux` / `ashmem_linux`（Ubuntu 22.04+ 安装 `linux-modules-extra` 即可满足）。
- **低延迟画面串流与触控协议**：
  - **Phase 0 快速落地**：同节点部署 [NetrisTV/ws-scrcpy](https://github.com/NetrisTV/ws-scrcpy) 连接本机 `127.0.0.1:5555`（ADB TCP），手机浏览器或 WebView 打开即可支持多点触控、软键盘与剪贴板。
  - **Phase 2 原生体验升级**：基于活跃维护的 [yume-chan/ya-webadb](https://github.com/yume-chan/ya-webadb)（Tango TypeScript 生态，支持浏览器/WebView 原生 **WebCodecs** 硬解）在 `Node-Agent` 中构建轻量 `WebSocket-to-ADB-TCP` 中继，获得比传统 MSE 更低的触控延迟与更稳的弱网恢复能力。
- **硬件选型与渲染参数铁律**：
  - **首选 ARM64（aarch64）`4C8G` VPS**（如 Hetzner CAX / Oracle ARM 等）：原生运行 ARM Android APK 零转译损耗，CPU 占用比 x86_64（需挂载 `libndk` / `libhoudini` 转译）直接腰斩。
  - **无 GPU 节点软渲染调优**：无 `/dev/dri` 时配置 `androidboot.redroid_gpu_mode=guest`（SwiftShader CPU 软渲染），并将虚拟屏幕设为 `720x1280`、`dpi=320`、`15–24fps`，聊天、AI 助手与图文浏览类 App 流畅可用且大幅省流。
  - **环境持久化**：挂载独立宿主机 `/data/redroid/<account_id>` 卷并固定设备序列号，重启容器后所有 App 登录态与数据完整保留；仅对强依赖 Google Play 的 App 才集成 GMS 镜像（会额外占用约 1–1.5GB 内存）。
- **平台边界说明**：Tier 3（`ReDroid`）面向原生 **Android APK** 应用；对于无网页版且仅提供 iOS 端的纯 iOS 应用，Linux VPS 容器无法原生运行，需通过对应 Web 替代方案或物理 iOS / macOS 节点中继方案承接。

---

## 第四部分：移动端 App 体验设计、技术栈选型、秒级切号与双向传输

### 4.1 移动端技术栈决策：Flutter vs. React Native

结合 [调研报告一](./01_github_ai_bridges_and_clients.md) 对现有移动端开源项目的实战剖析，本方案在 Phase 1–2 **明确推荐采用 Flutter（Dart + Riverpod + Drift SQLite）干净自研**：

| 评估维度 | **Flutter（强烈推荐）** | React Native（Expo / 原生桥接） |
| :--- | :--- | :--- |
| **同领域成功先例验证** | **AI 聊天 + 多 VPS 运维双重闭环已获验证**：`Chevey339/kelivo`、`cogwheel0/conduit` 验证了极速流式 Markdown/MCP；`lollipopkit/flutter_server_box` 验证了多 VPS 实时监控、Docker 控制与 SFTP 双向文件浏览 | `CherryHQ/cherry-studio-app` 虽优秀，但因重度依赖富文本原生模块（如 `react-native-enriched-markdown`）无法用 Expo Go 调试，仍需维护复杂的 iOS/Android 原生构建管线 |
| **高频切号与列表渲染帧率** | Skia/Impeller 自绘引擎，在流式 Token 高频刷新、多账号切换动画与大消息树渲染上双端（iOS/Android）120Hz 表现高度一致 | JS Bridge / JSI 在复杂流式 Markdown 渲染与高频 WebSocket 帧反序列化时更易出现双端调优差异 |
| **底层网络与实时画面集成** | 原生插件生态成熟：`flutter_webrtc`、Rust FFI（可复用高频加密/压缩逻辑）、`drift`（类型安全 SQLite）、原生 Share Extension（iOS/Android 系统分享直传） | WebRTC 与原生分片后台上传同样需要大量原生代码桥接，双端排障成本更高 |
| **开源协议（License）合规性** | 从零干净编写外壳代码，**100% 自主版权**，彻底避开 `kelivo`、`cherry-studio-app`、`flutter_server_box` 的 **AGPL-3.0** 与 `conduit` 的 **GPL-3.0** 强传染性约束 | 同理若直接 Fork `cherry-studio-app` 也受 AGPL-3.0 限制 |

### 4.2 统一移动中枢信息架构（UX & 防误发设计）

App 围绕 **“账号即独立隔离舱”** 的心智模型设计，彻底消灭多工具来回切换的割裂感：

1. **顶部/左侧常驻「账号 × VPS 身份胶囊栏」**：
   - 每个胶囊卡片一目了然地呈现：`[平台徽标]` + `账号别名（如 Muse-US-01）` + `VPS 地区国旗与 IP 末段（US · .142）` + `在线延迟（42ms）` + `会话健康灯（绿正常 / 黄临期 / 红需接管）`。
   - **视觉防误发安全护栏**：为每个账号绑定专属强调色条（如 Muse-01 为靛蓝、Gemini-02 为翡翠绿、App-03 为琥珀橙），输入框占位符强制显示 `发送至 [Muse-US-01 @ US-VPS-01]`，彻底避免切错号误发隐私信息。
2. **每个账号隔离舱内的统一三栏（3-Tab）工作区**：
   - **Tab 1 — `对话（Chat）`**：Tier 1 账号默认首屏。原生流式 Markdown / 代码块渲染、语音输入、图片/文件一键附带发送、支持直接预览 Muse `delta.presentation` 返回的图集/文档产物并保存至相册。
   - **Tab 2 — `实时画面（Live Screen）`**：Tier 2（Web）与 Tier 3（Android）账号默认首屏；Tier 1 账号点击右上角“人工接管/查看桌面”即瞬间切入。内置虚拟触控板、双指缩放、软键盘唤起、画质帧率调节（省流 15fps / 流畅 30fps）与“操作完成并刷新 Cookie”快捷按钮。
   - **Tab 3 — `文件与节点（Files & Node）`**：手机 ↔ 当前 VPS 工作区的双向文件管理器（支持多选上传、断点续传进度条、在线预览与下载）、**作用域剪贴板快捷按钮**（`推送手机剪贴板 → 当前 VPS` / `拉取当前 VPS 剪贴板 → 手机`）、以及 VPS CPU/内存/磁盘监控、容器一键重启/休眠和保活巡检日志。

### 4.3 亚秒级（<100ms）实时账号切换架构

为了在管理 10–30 个账号节点时做到“点哪切哪、零白屏等待、低电耗”：

1. **本地 Drift SQLite 优先渲染（Cache-First UI）**：所有账号的近期消息流、未发送草稿、文件目录快照与节点状态均持久化缓存在手机本地 SQLite。用户点击切换账号时，UI 在 **<30ms** 内直接从本地库渲染完整个界面，完全无 Loading 转圈。
2. **单连接多路复用长通道（Multiplexed WSS）**：手机 App **绝不**向 20 台 VPS 同时建立 20 条独立 TCP/TLS 连接（会导致移动网络频繁切基站断链和严重耗电）。手机仅维护 **1 条**至 Control Plane 的加密 `WSS /v1/mobile/mux` 长连接，消息帧携带 `{"account_id": "muse-us-01", "seq": 1042, "type": "delta"}`；切换账号仅是在同一条 WSS 上订阅增量游标（Delta Cursor）同步未读消息，通常 **<100ms** 即可对齐最新云端状态。
3. **重资源按需激活（Lazy Stream Activation）**：只有当前处于前台且打开 Tab 2 的 **1 个账号**才会开启 WebRTC/WebCodecs 视频流；切走至另一账号后自动发送 `stream.pause` 指令休眠原节点编码器，既保证秒切不卡顿，又节省手机流量与 VPS CPU。

### 4.4 双向信息、文件与作用域剪贴板传输管线

通过 **“直传断点续传 + 离线对象中转 + 严格作用域剪贴板”** 三位一体管线，实现手机与指定 VPS 之间无摩擦的数据双向流转：

```mermaid
sequenceDiagram
    participant Phone as 手机 App
    participant CP as Control Plane 网关
    participant NA as 目标 VPS Node-Agent
    participant App as 目标账号隔离环境

    Note over Phone,App: 场景一 手机上传大文件或图片至指定账号 - 抗弱网断点续传
    Phone->>CP: 1. 携带目标 account_id 发起 tus 分片上传
    alt 目标 VPS 在线 - 默认快路径
        CP->>NA: 2a. 经私网隧道流式转发至本机 tusd
        NA->>App: 3a. 落盘 /workspace/inbox 并投递至 Muse 沙箱或 Gemini
    else 目标 VPS 临时重启或休眠 - 离线降级路径
        CP->>CP: 2b. 暂存 MinIO 加密中转桶并返回预签名任务 ID
        NA->>CP: 3b. 节点恢复上线后主动拉取至 /workspace/inbox
        NA->>App: 4b. 自动投递至目标账号工作区
    end

    Note over Phone,App: 场景二 云端 AI 产物或容器文件自动回传手机
    App-->>NA: 5. Muse delta.presentation 下载产物或写入 /workspace/outbox
    NA-->>CP: 6. 通过 WSS 多路复用推送文件元数据与缩略图卡片
    CP-->>Phone: 7. 聊天流实时渲染预览卡片 - 按需经 dufs Range 拉取原文件

    Note over Phone,App: 场景三 作用域隔离剪贴板 - Scoped Clipboard
    Phone->>CP: 8. 触发同步剪贴板 - 严格绑定当前激活 account_id
    CP->>NA: 9. 仅写入目标单台 VPS 剪贴板通道 - 严禁跨节点广播
```

> **作用域剪贴板（Scoped Clipboard）安全机制说明**：借鉴 [Sathvik-Rao/ClipCascade](https://github.com/Sathvik-Rao/ClipCascade) 及 `Neko`/`Selkies` 剪贴板通道理念，但**绝不做全局多机广播**。剪贴板通道与当前选中的 `account_id` 强绑定，并默认采取“显式一键推送/拉取”或“仅在打开该节点 Tab 2 期间同步”，避免把 A 账号的密码、私钥或私密文案泄漏到 B 账号所在的 VPS 内存中。

---

## 第五部分：合规养号与保活引擎（Compliant Account Warming & Keep-Alive）

> **不可逾越的合规红线声明**：
> 1. **严禁集成任何验证码自动打码或绕过组件**（严禁接入 2Captcha、CapSolver、Cloudflare Turnstile 破解器或反机器人对抗脚本）。
> 2. **严禁编写任何社媒虚假互动或垃圾自动化脚本**（严禁批量点赞、自动刷评、群发私信、模拟虚假社交活跃度）。
> 3. **一切风控挑战、登录过期、2FA/Passkey 与人机校验全部交由用户本人操作（Human-in-the-Loop）**。本模块设计的唯一目标是**维持个人合法账号的设备环境恒定性、及时发现掉线、通过真正对个人有价值的轻度 AI 日常任务保持自然活跃，并在需要人工介入时将操作阻力降到 3 秒以内**。

### 5.1 合规保活四大工程支柱

1. **支柱一：物理级恒定环境与持久化指纹锁定（Consistency > Spoofing）**
   - **固定 IP 与零迁移**：1 账号永久绑定 1 台固定独立 IP 的 VPS，严禁把同一个账号的 Cookie 导出到不同地区 VPS 轮换使用。
   - **持久化目录快照**：浏览器 `user-data-dir`（含 Cookies、IndexedDB、LocalStorage、Service Worker）与 ReDroid `/data` 均挂载至宿主机持久化卷 `/data/profiles/<account_id>`，每日凌晨做本地加密增量快照，防止容器崩溃或更新导致环境重置。
   - **环境参数对齐**：容器启动环境变量锁定与 VPS 所在地区一致的 `TZ`（如 `America/Los_Angeles`）、`LANG`（如 `en_US.UTF-8`）、固定视口分辨率与主流稳定 User-Agent，保持“同一台个人电脑长期稳定使用”的自然特征。**严禁采用随机指纹或反检测/反机器人绕过类工具**（如 [daijro/camoufox](https://github.com/daijro/camoufox)、[Kaliiiiiiiiii-Vinyzu/patchright](https://github.com/Kaliiiiiiiiii-Vinyzu/patchright)、[CloakHQ/CloakBrowser-Manager](https://github.com/CloakHQ/CloakBrowser-Manager) 等），既避免设备频繁变脸破坏长期信任度，也守住全人工接管的合规红线。

2. **支柱二：低侵扰会话健康看门狗 + 死手开关监控（Dead-Man's-Switch）**
   - **只读低频巡检**：每台 VPS 的 `Node-Agent` 每 **30–60 分钟（叠加随机抖动）** 执行一次轻量只读探活：
     - Meta Muse：验证 Noise-XX 会话心跳与 `hatch_sess` 剩余有效期。
     - Google Gemini：确认 `HanaokaYuzu/Gemini-API` 后台 `__Secure-1PSIDTS` 自动刷新成功，检测是否出现 `HTTP 401/403` 或重定向至 `accounts.google.com`。
     - 通用 Web/Android：检查容器进程健康与目标页是否存在“登录过期 / Verify it's you”状态标志。
   - **双保险可观测性**：控制面部署 [louislam/uptime-kuma](https://github.com/louislam/uptime-kuma) 实时展示所有 VPS 节点在线状态，并搭配 [healthchecks/healthchecks](https://github.com/healthchecks/healthchecks) 实现死手开关——每个 `Node-Agent` 巡检完成后向 `healthchecks` 发送一次心跳 Ping；若某台 VPS 因宕机或 OOM 超过 **2 小时** 未上报心跳，系统自动推送离线告警，彻底消除“静默掉线半个月才发现”的隐患。

3. **支柱三：真实价值的带抖动个人 AI 日常任务（Jittered Personal Check-in）**
   - 相比毫无意义的定时发送 `"ping"` 或 `"hi"`，针对 Meta Muse、Google Gemini 这类个人 AI 助手，**最健康、最合规的活跃方式是让账号真正服务于用户每日的个人知识工作流**：
     - 例如：每天由对应账号自动执行 1–2 次个人专属任务——整理用户订阅的技术 RSS 晨报摘要、将一条个人收藏的英文备忘翻译归纳、或汇总昨日个人工作笔记并自动回传卡片到手机 App 供用户阅读。
   - **人类节律时间窗与随机抖动**：
     - 严格限定在 VPS 当地时区的正常人类活跃时段（如 `08:30–22:00`），每次计划触发时间叠加 **`±30` 至 `±90` 分钟的随机抖动**，绝不在整点 `08:00:00` 机械触发；周末与节假日自动降低频次。
     - **零重试暴力轰炸**：一旦单次交互收到 `HTTP 429` 限流、异常跳转或未知结构，调度器**立即指数退避并自动熔断暂停**，绝不死循环重试触发账号封禁。

4. **支柱四：毫秒级推送告警 → 一键 Deep-Link → 手机 WebRTC 人工接管**
   - 控制面集成 [caronc/apprise](https://github.com/caronc/apprise) 统一告警分发路由：
     - **iOS 首选**：自托管 [Finb/bark-server](https://github.com/Finb/bark-server) + [Finb/Bark](https://github.com/Finb/Bark)（走原生苹果 APNs，锁屏不杀后台，延迟 <1 秒，点击通知通过 `url=hubapp://takeover?account=muse-us-01` 直接拉起 App 接管页）。
     - **Android / 双持首选**：自托管 [binwiederhier/ntfy](https://github.com/binwiederhier/ntfy)（无 GMS 设备可选 [gotify/server](https://github.com/gotify/server)），支持在手机通知栏直接显示两个交互按钮：**`[立即接管画面]`**（直达 WebRTC/Selkies 实时视图）与 **`[静默暂停 24h]`**（调用控制面 Webhook 暂缓提醒）。

### 5.2 合规保活与人工接管状态机（Mermaid）

```mermaid
stateDiagram-v2
    [*] --> ACTIVE: 节点就绪 - 独立VPS IP 与持久化 Profile
    ACTIVE --> CHECKING: 低频看门狗或带抖动个人 AI 日程触发
    CHECKING --> ACTIVE: 会话有效且响应正常 - 上报 Healthchecks 心跳
    CHECKING --> CHALLENGE_DETECTED: 检测到 401/403 或登录跳转 / 2FA / 人机校验
    CHALLENGE_DETECTED --> PAUSED_AWAITING_HUMAN: 立即熔断暂停全部自动化任务
    PAUSED_AWAITING_HUMAN --> HUMAN_TAKEOVER: Bark 或 ntfy 推送 Deep-Link 手机一键打开实时画面
    HUMAN_TAKEOVER --> VERIFYING: 用户本人手动完成登录或验证并点击恢复
    VERIFYING --> ACTIVE: 导出新 Cookie 落盘并校验通过
    VERIFYING --> PAUSED_AWAITING_HUMAN: 校验未通过 - 保持熔断等待人工确认
```

---

## 第六部分：VPS 硬件选型、成本预算矩阵与三阶段实施路线图

### 6.1 VPS 节点档位规格与单价参考矩阵

为避免盲目全量采购高配机器造成浪费，按账号所运行的适配层级（Tier 1 / 2 / 3）实施**差异化硬件分级选型**：

| 节点类型 | 推荐硬件规格 | 参考市场月费（独立 IPv4） | 适用承载负载 | 必须配置的系统硬性参数 |
| :--- | :--- | :--- | :--- | :--- |
| **中心控制面与网关节点（1 台共享）** | `2C2G` 或 `2C4G` + 40GB SSD（优选距手机网络延迟低区域） | \$5–\$10/月 | `Caddy` 网关 + `Control Plane` + `Headscale`/`frps` + `Uptime Kuma` + `Healthchecks` + `ntfy`/`bark-server`（可选 `MinIO`） | 开启 BBR 拥塞控制；开放公网 `443/TCP`（及可选 WireGuard/frp 端口） |
| **轻量 Tier 1 账号节点（经济型）** | `1C2G` + 20GB SSD | \$3–\$5/月 | 1 个 Meta Muse（`muse-cli` Noise-XX 直连）或 1 个 Google Gemini（`Gemini-API`）常驻 + **按需冷启动** `jlesage/docker-firefox` 人工接管 | **强制开启 2GB Swap**；禁用 24×7 常驻 WebRTC 视频流；接管完毕自动停用浏览器容器 |
| **主力全能 Web 节点（甜点推荐）** | `2C4G` + 40GB SSD | \$6–\$12/月 | Tier 1 结构化 Chat Bridge + **常驻 Tier 2 可视化容器**（`linuxserver/docker-chromium` Selkies 或 `m1k1o/neko` v3），支持随时秒开手机远程画面 | **强制 Docker `--shm-size=1gb` 至 `2gb`**（防 Chromium 报 `"Aw, Snap!"` 崩溃）+ 2GB Swap + 30 秒空闲自动停流省 CPU |
| **原生 Android 云手机节点（Tier 3）** | **ARM64 `4C8G`** + 60GB SSD（优先 aarch64 免转译） | \$10–\$25/月（视厂商与 ARM/x86 架构而定） | `ReDroid` 原生 Android-in-Docker + `ws-scrcpy` / `ya-webadb` 中继 + 双向文件与保活 | 提前校验 `CONFIG_ANDROID_BINDER` / `ashmem` 内核模块；无 GPU 设 `androidboot.redroid_gpu_mode=guest`、`720x1280@15-24fps` |

#### 典型部署规模月度总成本估算

| 部署规模场景 | 节点配比示例 | 预估月度基础设施总费用 | 适用人群 |
| :--- | :--- | :--- | :--- |
| **个人起步验证（3 账号）** | 1 台控制面（\$5）+ 2 台 `1C2G` Tier 1（\$8）+ 1 台 `2C4G` Tier 2（\$8） | **约 \$21/月** | Phase 0 验证 2 个 Muse/Gemini + 1 个通用 Web 账号 |
| **个人主力矩阵（10 账号）** | 1 台控制面（\$8）+ 5 台 `1C2G` Tier 1（\$20）+ 4 台 `2C4G` Tier 2（\$36）+ 1 台 ARM64 `4C8G` Tier 3（\$15） | **约 \$79/月** | 覆盖多组 Muse、Gemini、高频 Web 应用与 1 台原生云手机 |
| **重度混合矩阵（20 账号）** | 1 台控制面（\$10）+ 10 台 `1C2G`（\$40）+ 8 台 `2C4G`（\$72）+ 2 台 ARM64 `4C8G`（\$30） | **约 \$152/月** | 规模化多地区独立 IP 账号协作与全品类 App 管理 |

#### Tier 3 VPS 采购前必跑内核自检脚本

```bash
# 1. 验证 ReDroid 必需的 binder / ashmem 支持（无需 /dev/kvm！）
grep -E "CONFIG_ANDROID_BINDER|CONFIG_ASHMEM" /boot/config-$(uname -r)
ls -l /dev/binder* /dev/ashmem 2>/dev/null || echo "需执行 modprobe binder_linux 或安装 redroid-modules"

# 2. 检查硬件架构（输出 aarch64 为最优 ARM64，零指令转译损耗）
uname -m

# 3. 检查物理 GPU 节点（普通云 VPS 无 /dev/dri 时启用 SwiftShader guest 软渲染）
ls -l /dev/dri 2>/dev/null || echo "无物理 GPU，ReDroid 启动参数需加 androidboot.redroid_gpu_mode=guest"
```

---

### 6.2 三阶段务实实施路线图（3-Phase Implementation Roadmap）

为了避免一上来陷入庞大自研泥潭、同时快速拿到真实线上反馈，建议严格按 **Phase 0 → Phase 1 → Phase 2** 渐进演进：

```mermaid
flowchart LR
    P0["Phase 0: 周末零代码拼装验证 (2-3 天)"] --> P1["Phase 1: 统一控制面 + Flutter 中枢 MVP (3-4 周)"]
    P1 --> P2["Phase 2: 内嵌实时画面 + 通用云手机平台 (4-5 周)"]
```

#### Phase 0：周末零代码快速拼装验证（耗时 2–3 天，0 行客户端代码）
- **核心目标**：用 100% 现成开源工具跑通“多台独立 IP VPS × Muse/Gemini 聊天 × 双向传文件 × 告警人工登录”，验证实际延迟、账号稳定性与 VPS 规格需求。
- **组件装配清单**：
  1. **组网**：所有账号 VPS 与手机先接入 [tailscale/tailscale](https://github.com/tailscale/tailscale)（免费支持最多 100 台设备，或自建 [juanfont/headscale](https://github.com/juanfont/headscale)），**确认关闭全部 Exit Node**。
  2. **各账号 VPS 部署**：
     - Muse 节点：部署 [duclm1x1/Muse-Chat-MCP](https://github.com/duclm1x1/Muse-Chat-MCP)（提供 OpenAI 接口）或 [nikships/muse-cli](https://github.com/nikships/muse-cli) + [linuxserver/docker-chromium](https://github.com/linuxserver/docker-chromium)（Selkies 远程浏览器）。
     - Gemini 节点：部署 [Nativu5/Gemini-FastAPI](https://github.com/Nativu5/Gemini-FastAPI)（内嵌 [HanaokaYuzu/Gemini-API](https://github.com/HanaokaYuzu/Gemini-API)）+ 持久化浏览器容器。
     - 文件服务：每台 VPS 挂载工作区运行 [gtsteffaniak/filebrowser](https://github.com/gtsteffaniak/filebrowser) 或 [sigoden/dufs](https://github.com/sigoden/dufs)。
     - （可选目录聚合）：若希望在单入口配置端点，可在控制面部署 [songquanpeng/one-api](https://github.com/songquanpeng/one-api)（MIT）或 [QuantumNous/new-api](https://github.com/QuantumNous/new-api)，**强制每台 VPS 独立 Channel + 独立唯一模型别名（如 `vps01-muse`、`vps02-gemini`）+ 关闭重试与跨渠道 Failover**。
  3. **手机端零代码安装**：
     - AI 聊天：安装 [Chevey339/kelivo](https://github.com/Chevey339/kelivo)（或部署 [lobehub/lobe-chat](https://github.com/lobehub/lobe-chat) PWA），按 VPS 配置独立端点手动切号对话。
     - 文件与 VPS 运维：安装 [lollipopkit/flutter_server_box](https://github.com/lollipopkit/flutter_server_box) 进行 SFTP 双向传文件、Docker 启停与资源监控。
  4. **监控与人工接管告警**：控制面运行 [louislam/uptime-kuma](https://github.com/louislam/uptime-kuma)，配合 [Finb/Bark](https://github.com/Finb/Bark) / [binwiederhier/ntfy](https://github.com/binwiederhier/ntfy) 推送 Selkies 接管链接至手机浏览器。
- **阶段验收标准**：手机能稳定与至少 2 台不同 IP 的 VPS（1 Muse + 1 Gemini）对话并互传图片文档；模拟登出后 10 秒内收到手机推送并通过浏览器重登恢复。

#### Phase 1：统一控制面 + `Node-Agent` + 自研 Flutter 中枢 MVP（耗时 3–4 周）
- **核心目标**：解决 Phase 0 的三大痛点——消除手机多 App 来回切换、彻底解决手机系统 VPN 槽位冲突、落地亚秒切号与自动保活看门狗。
- **核心交付物**：
  1. **边缘网关与控制面（Go + Caddy）**：上线 `Caddy` HTTPS/WSS + 设备 mTLS/JWT 网关 + 后端 `Headscale`/`frp` 隧道（手机彻底卸载 VPN 依赖），提供 `WSS /v1/mobile/mux` 多路复用通道与 1:1 账号注册表。
  2. **标准化 `Node-Agent`（v1）**：统一封装 `muse-cli`（Noise-XX 主通道 + Chrome 9222 Cookie 自动导出）与 `Gemini-API` 适配器、集成 `tus/tusd` 分片上传 + `sigoden/dufs` 工作区访问、实现合规保活看门狗状态机 + `healthchecks` 心跳 + `apprise` 推送。
  3. **干净自研 Flutter 移动 App（v1）**：实现“账号 × VPS 身份胶囊栏”、Drift SQLite 亚秒级切号缓存、原生流式聊天（Tab 1）、双向文件/断点续传/作用域剪贴板抽屉（Tab 3），以及点击 Bark/ntfy Deep-Link 自动打开应用内安全 WebView 接管 Selkies/Neko 登录画面。
- **阶段验收标准**：单 App 替代全部零散工具；切换账号 UI 响应 <100ms；手机不开启任何系统 VPN 即可直连全球 10 台 VPS；地铁弱网上传 50MB PDF 断点续传成功率 100%。

#### Phase 2：内嵌原生实时画面与全品类 Web/Android 通用接管平台（耗时 4–5 周）
- **核心目标**：将“其他任意 Web 应用”与“纯原生手机 App”全面纳入统一交互体系，打造极致的 Tab 2 实时触控体验与高可用数据保障。
- **核心交付物**：
  1. **App 内嵌低延迟可视化引擎（Tab 2）**：在 Flutter 客户端内深度集成 WebRTC（对接 `m1k1o/neko` v3 / `selkies`）与基于 [yume-chan/ya-webadb](https://github.com/yume-chan/ya-webadb)（WebCodecs）的云手机串流视图，支持自定义触控手势、软键盘、剪贴板无缝同步与 30 秒切走自动停流休眠。
  2. **Tier 2 / Tier 3 自动化编排模板**：提供 Docker Compose 一键初始化脚本，支持快速纳管新购 VPS 为“Tier 2 通用 Web 节点”或“Tier 3 ARM64 `ReDroid` 云手机节点”，并上线“个人价值定时 AI 日程”可视化规则配置页（含时区活跃窗口与随机抖动滑块）。
  3. **企业级离线与灾备增强**：控制面挂载 [minio/minio](https://github.com/minio/minio) 实现 VPS 离线时的异步大文件队列投递；`Node-Agent` 增加持久化 Profile 每日加密增量备份与一键迁移恢复能力。
- **阶段验收标准**：从买好一台新 VPS 到纳管入手机 App（支持聊天或 Web/Android 画面接管）全流程 <5 分钟；全品类 App 切换与双向文件协作流畅稳定。

---

### 6.3 关键工程风险与缓解策略清单

| 风险类别 | 潜在故障表现 | 架构级缓解措施 |
| :--- | :--- | :--- |
| **上游私有协议变更** | Meta Muse 更新 Noise-XX/Protobuf 帧结构或 Google 调整 Gemini 网页接口导致 Tier 1 报错 | Tier 1 均配置**热备浏览器降级通道**（`Muse-Chat-MCP` / `WebAI-to-API` / 官方 `Playwright`），且 Tier 2 可视化画面永远作为终极零失效兜底 |
| **低配 VPS OOM 与软编码过载** | Chromium 共享内存不足报 `"Aw, Snap!"`，或无 GPU 软编码占满 CPU 导致容器假死 | 强制 Docker `--shm-size=1gb/2gb` + 宿主机 2GB Swap；1C2G 严禁常驻视频流；2C4G 实施 30 秒无人观看自动暂停编码推送 |
| **手机系统单 VPN 槽位冲突** | 手机开启代理软件后无法再开 Tailscale VPN，导致无法连接账号 VPS | 采用**南北向 Caddy HTTPS/WSS+mTLS 网关 + 东西向 Headscale/frp 隧道**双层解耦，手机 App 完全不依赖系统 VPN |
| **账号串号与隐私误发** | 用户切错账号发出私密消息，或全局剪贴板把 A 号敏感文本同步至 B 号 VPS | 路由层硬编码 Sticky Pinning 禁用 Failover；UI 强制专属主题色条与输入框目标节点提示；实施严格单节点**作用域剪贴板** |
| **开源许可证与分发边界风险** | 混用 AGPL-3.0 / GPL-3.0 / SSPL-1.0 / 无显式 LICENSE 组件用于闭源商用或 SaaS 引发合规风险 | **清晰区分个人自托管与商业分发**：① **个人/内部自托管**使用未修改的 AGPL/GPL/SSPL 容器（`Gemini-API`、`MinIO`、`docker-chromium` 等）无分发义务，完全合法；② **若未来闭源商用/SaaS**：Control Plane、`Node-Agent` 与 Flutter 移动端外壳坚持**从零干净自研**并与第三方组件进程/容器解耦，同时将 `Gemini-API`（AGPL-3.0）/`Gemini-FastAPI`（无显式 LICENSE）替换为官方 Gemini API 或 Apache-2.0 `microsoft/playwright` 适配，将 `MinIO`（AGPL-3.0）替换为云 S3/R2 或宽松协议对象存储，将 `docker-chromium`（GPL-3.0）替换为 Apache-2.0 的 `m1k1o/neko`，并避开 SSPL-1.0 的 `browserless` |
