# Multi-VPS Multi-Account Mobile Hub（多 VPS 隔离账号移动中枢 MVP）

> **一句话定位**：面向持有多个高价值个人 AI 与应用账号（**Meta Muse**、**Google Gemini**、任意 **Web 应用** 与 **原生 Android App**）的用户，通过 **1 账号永久绑定 1 台独立 IP VPS（Strict 1:1 Sticky Pinning）** + **双层解耦安全组网（零手机 VPN 槽位冲突）** + **自研 Flutter 统一移动中枢**，实现亚秒级切号对话、抗弱网 `tus` 断点续传双向传文件、作用域隔离剪贴板、Web/Android 实时可视化触控接管，以及合规保活看门狗闭环。

---

## 📱 3 步获取并安装 Android APK 到手机（GitHub Actions 云端打包）

无需在本机安装 Android Studio、Java 或 Flutter SDK，利用本仓库内置的云端签名打包流水线与一键推送脚本，**3 步即可在安卓手机上直接下载安装正式签名版 App（`多VPS账号中枢`）**：

### 第 1 步：创建 GitHub 空仓库并一键推送触发云端打包
1. 登录 GitHub 创建一个**空仓库**（推荐设为 **Private 私有**，或 Public 公开，**切勿勾选** Initialize with README / .gitignore）。
2. 在 Windows PowerShell 中进入本项目根目录，运行一键推送脚本：
   ```powershell
   .\push_to_github_and_build_apk.ps1 -RepoUrl https://github.com/<用户名>/<仓库名>.git
   ```
   > 脚本会自动校验 `main` 分支干净状态、拦截 `.env`/`.p12`/`.jks` 等敏感私钥泄露风险、推送代码至 GitHub，并在终端直接打印可点击的 **Actions 编译进度链接** 与 **Release APK 手机直链**。

### 第 2 步：等待约 3–4 分钟，手机直达下载正式签名 APK（并固定签名密钥）
1. GitHub Actions 工作流 **`Build Flutter Mobile Hub APK`** 会自动完成 `flutter analyze`、`flutter test`、Release 密钥签名与 `flutter build apk --release`，并自动发布到 GitHub **`Releases`（`v1.0.0-latest`）**。
2. 直接用 Android 手机浏览器打开仓库的 **`Releases` 页面**（`https://github.com/<用户名>/<仓库名>/releases/latest`；私有仓库也可在 **Actions → Build Flutter Mobile Hub APK → Artifacts** 下载 `multi-vps-mobile-hub-release-apk`），下载并安装 **`multi-vps-mobile-hub-v1.0.0.apk`**。
3. **【重要 · 固定升级签名密钥】**：首次云端构建会自动生成签名密钥并在该次 Actions 运行页的 **Artifacts** 中上传 **`signing-keystore-backup`**。请将其下载解压得到 `upload-keystore.jks`，转为 Base64 后保存到 GitHub 仓库的 **Settings → Secrets and variables → Actions → New repository secret**：
   - Name: `ANDROID_KEYSTORE_BASE64`
   - Secret（PowerShell 一键复制 Base64）：
     ```powershell
     [Convert]::ToBase64String([IO.File]::ReadAllBytes(".\upload-keystore.jks")) | Set-Clipboard
     ```
   固定该 Secret 后，未来每次更新代码打出的新 APK 均可**直接覆盖安装**，绝不会清除手机本地 SQLite 聊天缓存与配对配置！

### 第 3 步：手机打开 `多VPS账号中枢` 并一键粘贴配对 JSON
1. 在手机桌面打开 **`多VPS账号中枢`**（首次打开即内置离线演示预览模式，可立即体验秒切胶囊栏、3-Tab 隔离舱与 Tier 3 云安卓虚拟导航栏）。
2. 按下文 [第 3 节](#3-中心控制面-vps-部署与-caddy-mtls-手机导入) 在控制面 VPS 运行 `sudo ./bootstrap_control_plane.sh`，复制终端末尾自动打印的 **「📱 手机 App 一键粘贴配对 JSON」**。
3. 进入手机 App 右上角 **「设置与节点」** 页面，点击 **`一键从剪贴板导入配对 JSON`**（若开启了双向 mTLS，同页点击 **`.p12 客户端证书导入`** 选择 `mobile-client.p12` 并填入密码），App 将自动持久化保存并在每次启动时自动重连！

---

## 目录

- [📱 3 步获取并安装 Android APK 到手机（GitHub Actions 云端打包）](#-3-步获取并安装-android-apk-到手机github-actions-云端打包)
1. [项目全景与目录结构](#1-项目全景与目录结构)
2. [本地快速启动与全链路自动化测试](#2-本地快速启动与全链路自动化测试)
3. [中心控制面 VPS 部署与 Caddy mTLS 手机导入](#3-中心控制面-vps-部署与-caddy-mtls-手机导入)
4. [账号 VPS 部署指南（Tier 1/2 Web 与 Tier 3 ReDroid 原生安卓）](#4-账号-vps-部署指南tier-12-web-与-tier-3-redroid-原生安卓)
5. [Flutter 客户端编译指南（本地编译与 GitHub Actions 云端出 APK）](#5-flutter-客户端编译指南本地编译与-github-actions-云端出-apk)
6. [合规养号保活与 Deep-Link 人工接管操作流程](#6-合规养号保活与-deep-link-人工接管操作流程)

---

## 1. 项目全景与目录结构

### 1.1 系统总体架构（双层解耦网络 + 三层应用适配）

系统将 **移动端接入** 与 **多 VPS 私网管控** 彻底解耦，避免 iOS/Android 仅允许 1 个系统 VPN Profile 的冲突；所有账号 VPS 均关闭公网管理端口且**严禁开启 Exit Node**，确保 100% 平台业务流量从各 VPS 自身原生公网 IP 直出：

```mermaid
flowchart TB
    subgraph Mobile["Flutter 移动端统一中枢 (零系统 VPN 冲突)"]
        Sw["账号胶囊秒切栏 (SQLite 本地缓存 <30ms)"]
        T1["Tab 1: 流式对话与富媒体卡片"]
        T2["Tab 2: Web/Android 实时触控与虚拟导航栏"]
        T3["Tab 3: tus 断点续传 / Range 下载 / 作用域剪贴板"]
        DL["Deep-Link 接管入口 (hubapp://takeover)"]
    end

    subgraph CP["中心控制面 VPS (2C2G-2C4G)"]
        Caddy["Caddy 边缘网关 (TLS 1.3 + 可选 mTLS + JWT)"]
        Hub["Control Plane (FastAPI + SQLite 1:1 Sticky Pinning)"]
        Mesh["东西向私网 (Headscale WireGuard 或 frps TLS)"]
        Alert["可观测与告警 (Uptime Kuma + ntfy + Bark)"]
    end

    subgraph NodeW["Tier 1/2 账号 VPS (独立原生 IP-A)"]
        NAW["Node-Agent (127.0.0.1:8090 + ProfileLock)"]
        AdpW["Muse / Gemini RPC + Selkies / Neko / Firefox"]
    end

    subgraph NodeA["Tier 3 ARM64 安卓 VPS (独立原生 IP-B)"]
        NAA["Node-Agent (tier3_android + adb)"]
        AdpA["ReDroid (127.0.0.1:5555) + ws-scrcpy (127.0.0.1:8000)"]
    end

    Mobile <-->|"单一 HTTPS/WSS + 可选 mTLS + JWT"| Caddy
    Caddy <--> Hub
    Hub --> Alert
    Alert -.->|"Bark / ntfy Deep-Link 推送"| DL
    Hub <-->|"私网隧道 (严禁开启 Exit Node)"| Mesh
    Mesh <--> NAW
    Mesh <--> NAA
    NAW --- AdpW
    NAA --- AdpA
```

### 1.2 核心工程保障

| 能力维度 | 工程落地机制 |
| :--- | :--- |
| **严格 1:1 粘性固定（Sticky Pinning）** | 控制面 SQLite 强制 `UNIQUE(account_id)` 与 `UNIQUE(node_id)` 唯一约束，跨号绑定直接返回 `HTTP 409 Conflict`；目标节点离线时直接返回 `NODE_OFFLINE_STICKY_PINNED`，绝不跨节点 Failover 或轮询池化 |
| **南北向零 VPN 冲突** | 手机仅通过 1 条 `WSS /v1/mobile/mux` + HTTPS 通道直连中心 `Caddy` 边缘网关，支持 TLS 1.3、Bearer JWT 与可选客户端 mTLS（`X-Client-Cert-DN`）双重认证 |
| **东西向零公网暴露 + 原生 IP 直出** | 账号 VPS 的 UFW 默认拒绝全部入站流量（仅保留 SSH）；`Headscale` 强制 `--accept-routes=false --advertise-exit-node=false`，或通过 `frpc` 主动 TLS 外连 `frps`；业务流量 100% 走本机原生公网 IP |
| **凭证不出 VPS** | Cookie（`hatch_sess`、`__Secure-1PSID`、`chmod 0600`）、浏览器 Profile（`/data/profiles/<account_id>`）与 ReDroid `/data`（`/data/redroid/<account_id>`）均以 `chmod 700` 仅保存在对应账号 VPS 本地 |
| **三层可插拔适配** | `tier1_rpc`（Meta Muse / Google Gemini 结构化流式对话与文件）+ `tier2_web`（Selkies Chromium / Neko v3 / 1C2G 按需 Firefox）+ `tier3_android`（无 KVM 依赖的 ReDroid + ws-scrcpy 原生安卓） |
| **抗弱网双向文件与作用域剪贴板** | 完整 `tus` 1.0.0 断点续传（节点离线时控制面自动暂存并在重连后自动 Flush 投递）、HTTP `Range`（`206 Partial Content`）下载、以及严格绑定单个 `account_id` 的作用域剪贴板（拒绝空值与 `*` 广播） |

### 1.3 仓库目录结构

```text
.
├── .gitignore                                 # 排除 .env / .p12 / .jks / SQLite / 构建缓存防泄密
├── push_to_github_and_build_apk.ps1           # Windows 一键推送 GitHub 并触发云端签名 APK 构建脚本
├── requirements.txt                           # Python 后端与自动化测试依赖
├── pyproject.toml                             # pytest-asyncio 与工程配置
├── README.md                                  # 本工程与运维部署手册
├── .github/
│   └── workflows/
│       └── build_mobile.yml                   # GitHub Actions 云端签名编译 APK 与自动发布 Release
├── backend/
│   ├── shared/
│   │   ├── protocol.py                        # 冻结线协议 Pydantic v2 模型与枚举
│   │   └── auth.py                            # HS256 JWT / 300s 一次性接管令牌 / mTLS DN 校验
│   ├── control_plane/
│   │   ├── config.py                          # 控制面环境变量配置 (CP_*)
│   │   ├── store.py                           # SQLite 1:1 粘性注册表 / 消息游标日志 / 离线暂存队列
│   │   ├── hub.py                             # 移动端多路复用 WSS <-> Agent 东西向路由与自动 Flush
│   │   ├── notifier.py                        # Bark (iOS) / ntfy (Android) Deep-Link 告警分发器
│   │   └── app.py                             # FastAPI ASGI 应用 (REST / tus / Range / Live WS 代理)
│   └── node_agent/
│       ├── config.py                          # 单 VPS 守护进程配置 (NodeAgentConfig)
│       ├── profile_lock.py                    # 跨平台 Profile 互斥锁 (防 Tier 1/2 并发损坏数据)
│       ├── clipboard.py                       # 严格单账号 ScopedClipboard (禁止跨节点广播)
│       ├── files.py                           # 本机 tus 1.0.0 分片上传与 Range 下载服务
│       ├── watchdog.py                        # 6 状态合规保活看门狗与本地时区抖动调度器
│       ├── app.py                             # Node-Agent FastAPI 服务与 ControlPlaneBridge 外连客户端
│       └── adapters/
│           ├── base.py                        # 抽象 AppAdapter 接口契约
│           ├── muse_adapter.py                # Tier 1: Meta Muse (Noise-XX / MCP / CDP 9222 抽取)
│           ├── gemini_adapter.py              # Tier 1: Google Gemini (FastAPI / 标准 Playwright)
│           ├── web_container_adapter.py       # Tier 2: Selkies / Neko / Firefox 容器与 30s 空闲休眠
│           └── redroid_adapter.py             # Tier 3: ReDroid + ws-scrcpy / ADB TCP / APK 推送
├── mobile_app/
│   ├── pubspec.yaml                           # 100% 干净自研 Flutter 客户端依赖 (零 AGPL/GPL 传染)
│   ├── analysis_options.yaml                  # Dart/Flutter 静态分析规则
│   ├── lib/
│   │   ├── main.dart                          # App 入口与 app_links Deep-Link 监听
│   │   ├── models/protocol.dart               # 与 backend/shared/protocol.py 100% 对齐的 Dart 模型
│   │   ├── data/                              # SQLite 秒切缓存 / 多路复用 WSS / tus 断点续传客户端
│   │   ├── state/hub_providers.dart           # Riverpod 状态管理与 Sticky Pinning 离线护栏
│   │   └── ui/                                # 胶囊切号栏 / 3-Tab 隔离舱 (含 Tier 3 安卓导航栏) / 设置页
│   └── test/                                  # 协议序列化、切号草稿隔离与 Tier 3 导航栏单测
├── deploy/
│   ├── control-plane/                         # 中心控制面 Dockerfile / Caddyfile / Compose / frps / 初始化脚本
│   ├── node-web-tier1-tier2/                  # Tier 1/2 Web 节点 Dockerfile / Compose / frpc / 初始化脚本
│   └── node-android-tier3/                    # Tier 3 ReDroid 原生安卓节点 Compose / frpc / 内核预检初始化脚本
├── tests/                                     # 单元 + 全链路 E2E 自动化测试套件
└── proposal/                                  # 前期开源生态调研、架构设计方案与合规核验审计报告
```

### 1.4 冻结 API 与 WebSocket 协议速查

| 接口路径 | 鉴权方式 | 作用说明 |
| :--- | :--- | :--- |
| `GET /healthz` | 公开 | 健康检查，返回 `{"status": "ok"}` |
| `GET /v1/accounts` / `POST /v1/accounts` | Bearer JWT (+ 可选 mTLS) | 查询全部节点摘要 / 注册严格 1:1 账号节点绑定（冲突返回 `409`） |
| `GET /v1/pairing-bundle` | Bearer JWT (+ 可选 mTLS) | 导出当前控制面 URL、JWT 与 mTLS 状态的一键配对 JSON |
| `POST /v1/accounts/{account_id}/takeover-token` | Bearer JWT | 签发 300 秒一次性人工接管令牌及 `hubapp://takeover?...` Deep-Link |
| `WSS /v1/mobile/mux?token=<jwt>` | JWT | 手机唯一多路复用通道（`subscribe`/`snapshot`/`chat.*`/`clipboard.*`/`health.update`/`file.event`/`stream.*`/`takeover.complete`） |
| `WS /v1/agent/stream` | `X-Agent-Token` + 仅私网 | 东西向 Agent 持久通道（公网 Caddy 对非私网 IP 强制返回 `403`） |
| `POST/HEAD/PATCH /v1/proxy/{node_id}/tus[/{upload_id}]` | Bearer JWT | `tus` 1.0.0 断点续传代理；节点离线时自动本地暂存并在重连后自动 Flush |
| `GET /v1/proxy/{node_id}/files[/{filename}]` | Bearer JWT | 文件列表与 HTTP `Range: bytes=start-end`（`206 Partial Content`）下载代理 |
| `ANY /v1/proxy/{node_id}/live[/*]` & `WSS .../live/ws` | 一次性接管令牌 / JWT / `hub_live_sess` | Tier 2 Web（Selkies/Neko/Firefox）与 Tier 3 Android（ReDroid/ws-scrcpy）完整实时画面 WebView 与触控交互代理 |

---

## 2. 本地快速启动与全链路自动化测试

本仓库后端完整兼容 **Windows 10/11** 与 **Linux/macOS**（Python 3.11+）。

### 2.1 安装依赖

```bash
python -m pip install -r requirements.txt
```

### 2.2 运行全链路自动化测试（推荐首先执行）

```bash
pytest tests/ -v
```

测试套件将自动验证以下核心场景（无需外部 VPS 或真实账号凭证，通过 `NODE_MOCK_UPSTREAM=true` 实现确定性端到端闭环）：
- **1:1 Sticky Pinning 防串号**：重复绑定返回 `409 Conflict`；节点断线返回 `NODE_OFFLINE_STICKY_PINNED` 绝不串号 Failover。
- **亚秒级切号增量游标**：`subscribe` 携带 `since_seq` 精确补齐断线增量消息。
- **双向文件与离线暂存**：`tus` 1.0.0 分片续传（含断点 `HEAD` 偏移恢复）、离线暂存与节点重连自动 Flush、HTTP `Range` `206` 下载。
- **作用域剪贴板隔离**：校验单账号读写隔离，拒绝 `*` 或空 `account_id` 广播。
- **合规保活状态机与人工接管**：模拟 `[SIMULATE_401]` / 安全挑战触发立即熔断（`PAUSED_AWAITING_HUMAN`）、自动签发 300s 一次性接管令牌并记录 Deep-Link 推送告警、通过 `/v1/proxy/{node_id}/live/ws` 模拟接管并执行 `takeover.complete` 恢复 `ACTIVE`。
- **Tier 3 ReDroid 原生安卓**：内核预检、虚拟导航栏（`BACK`/`HOME`/`RECENTS`）控制、ADB 文件投递与 APK 安装追踪。

### 2.3 本地一键联调启动（Mock 模式体验）

在项目根目录开启 2 个终端即可在本地联调 Control Plane 与 Node-Agent：

**终端 1：启动中心控制面（监听 `127.0.0.1:8080`）**

```bash
# Linux / macOS
export CP_JWT_SECRET="local-dev-jwt-secret"
export CP_AGENT_TOKEN="local-dev-agent-token"
uvicorn backend.control_plane.app:app --host 127.0.0.1 --port 8080
```

```powershell
# Windows PowerShell
$env:CP_JWT_SECRET = "local-dev-jwt-secret"
$env:CP_AGENT_TOKEN = "local-dev-agent-token"
uvicorn backend.control_plane.app:app --host 127.0.0.1 --port 8080
```

**终端 2：启动本地模拟 Muse 节点（监听 `127.0.0.1:8090` 并主动连入控制面）**

```bash
# Linux / macOS
export NODE_ID="vps-local-01"
export ACCOUNT_ID="muse-local-01"
export ACCOUNT_ALIAS="Muse-Local-01"
export PLATFORM_TYPE="muse"
export TIER="tier1_rpc"
export LIVE_ENGINE="selkies"
export AGENT_TOKEN="local-dev-agent-token"
export CONTROL_PLANE_WS_URL="ws://127.0.0.1:8080/v1/agent/stream"
export ADVERTISE_HTTP_URL="http://127.0.0.1:8090"
export NODE_MOCK_UPSTREAM="true"
uvicorn backend.node_agent.app:app --host 127.0.0.1 --port 8090
```

**生成本地测试 JWT 并验证健康状态**：

```bash
python -c "from backend.shared.auth import issue_jwt; print(issue_jwt('mobile-user', 'local-dev-jwt-secret', expires_in=86400))"
curl http://127.0.0.1:8080/healthz
```

---

## 3. 中心控制面 VPS 部署与 Caddy mTLS 手机导入

### 3.1 服务器前置要求

- **推荐配置**：`2C2G` 或 `2C4G` + 40GB SSD（Ubuntu 22.04 / 24.04 LTS），参考月费约 **\$5–\$10/月**，建议选择距日常手机网络延迟较低的区域。
- **域名解析**：提前将 `HUB_DOMAIN`（如 `hub.example.com`）的 DNS `A` 记录指向该控制面 VPS 公网 IP。

### 3.2 一键初始化与启动堆栈

```bash
git clone <你的仓库地址> multi-vps-hub
cd multi-vps-hub/deploy/control-plane

# 1. 复制环境变量并修改 HUB_DOMAIN / ACME_EMAIL（脚本也会自动生成强随机密钥）
cp .env.example .env
chmod 600 .env
nano .env

# 2. 执行生产初始化脚本（开启 TCP BBR、锁定 UFW 防火墙、签发 mTLS CA 与手机 .p12、拉起全栈容器）
chmod +x bootstrap_control_plane.sh
sudo ./bootstrap_control_plane.sh
```

脚本执行完毕后将自动完成：
1. 开启 Linux **TCP BBR** 拥塞控制（`/etc/sysctl.d/99-hub-bbr.conf`）。
2. 配置严格 **UFW 防火墙**：仅放行 `SSH`、`80/tcp`（ACME 自动续签）、`443/tcp+udp`（Caddy HTTPS/WSS）、`7000/tcp`（`frps` 强制 TLS 入口）与 `41641/udp`（WireGuard/Headscale）。`control-plane:8080`、`uptime-kuma:3001`、`ntfy:8082`、`bark-server:8083` 全部仅绑定 `127.0.0.1`。
3. 在 `certs/public/ca.crt` 签发 10 年私有 mTLS 根证书（仅此公钥目录只读挂载入 Caddy），在 `certs/private/`（`chmod 700`，绝不挂载入公网容器）生成私钥与手机端证书包 `mobile-client.p12`。
4. 启动完整 Compose 堆栈：`caddy`、`control-plane`、`headscale`、`frps`、`uptime-kuma`、`ntfy`、`bark-server`。

> **安全访问 Uptime Kuma 监控面板**：切勿将 3001 端口对公网放行，请通过本地 SSH 隧道访问：
> ```bash
> ssh -L 3001:127.0.0.1:3001 root@<控制面IP>
> # 然后在本地浏览器打开 http://127.0.0.1:3001
> ```

### 3.3 开启 Caddy 双向 mTLS 与手机证书导入步骤

默认首次部署时 `CADDY_TLS_MODE=standard`（自动 HTTPS TLS 1.3 + Bearer JWT），便于先验通域名与接口；建议验证无误后升级为 **mTLS + JWT 双因子防护**：

1. **安全下载手机端 `.p12` 证书包**（务必走 `scp`/SFTP，严禁明文 HTTP 传输）：
   ```bash
   scp root@<控制面IP>:/path/to/multi-vps-hub/deploy/control-plane/certs/private/mobile-client.p12 ./
   # 导入密码位于控制面 .env 中的 MTLS_P12_PASSWORD
   ```
2. **导入至 iOS 设备（iPhone / iPad）**：
   - 将 `mobile-client.p12` 通过隔空投送（AirDrop）或本地「文件」传到手机并轻点安装。
   - 打开 **设置 → 已下载描述文件 → 安装**，输入锁屏密码与 `MTLS_P12_PASSWORD` 完成客户端个人身份证书导入。
3. **导入至 Android 设备**：
   - 将 `mobile-client.p12` 拷贝至手机存储。
   - 打开 **设置 → 安全与隐私 → 加密与凭据 → 安装证书 → VPN 和应用用户证书**，选择 `mobile-client.p12` 并输入 `MTLS_P12_PASSWORD`，命名如 `MultiVPSHub-Client`。
4. **在控制面启用严格 mTLS 校验**：
   编辑 `deploy/control-plane/.env`：
   ```dotenv
   CADDY_TLS_MODE=mtls
   CADDY_MTLS_MODE=require_and_verify
   CP_REQUIRE_MTLS=true
   CP_ALLOWED_CLIENT_CERT_DNS=CN=mobile-hub-phone
   ```
   重建网关与控制面生效：
   ```bash
   cd deploy/control-plane
   docker compose up -d --force-recreate caddy control-plane
   ```
   此时未携带受信任客户端证书的任意公网探测均在 TLS 握手层直接被 Caddy 拒绝，同时 Caddy 会清洗客户端伪造请求头并仅注入经过 TLS 校验的 `X-Client-Cert-DN` 供后端二次校验。此外，公网直接访问 `/v1/agent/stream` 始终返回 `403 Forbidden`。

---

## 4. 账号 VPS 部署指南（Tier 1/2 Web 与 Tier 3 ReDroid 原生安卓）

### 4.1 硬件规格与月度成本参考矩阵

| 节点角色 | 推荐规格 | 参考月费（独立 IPv4） | 承载业务与关键系统参数 |
| :--- | :--- | :--- | :--- |
| **中心控制面（1 台共享）** | `2C2G` / `2C4G` + 40GB SSD | \$5–\$10/月 | Caddy + Control Plane + Headscale/frps + Uptime Kuma + ntfy + Bark；开启 TCP BBR |
| **经济型 Tier 1 节点** | `1C2G` + 20GB SSD | \$3–\$5/月 | 1 个 Muse 或 Gemini 常驻 + 按需冷启 `jlesage/firefox`（`WEB_AUDIO=0`）人工接管；强制 **2GB Swap** |
| **主力全能 Tier 1/2 Web 节点** | `2C4G` + 40GB SSD | \$6–\$12/月 | Tier 1 对话桥接 + 常驻 `linuxserver/chromium`（Selkies）或 `m1k1o/neko` v3；强制 **`shm_size: "2gb"`** + 2GB Swap |
| **原生 Android 云手机节点（Tier 3）** | **ARM64 (`aarch64`) `4C8G`** + 60GB SSD | \$10–\$25/月 | `ReDroid` + `ws-scrcpy` + `Node-Agent`；无需 `/dev/kvm`，仅需 `binder_linux`；无 GPU 用 `guest` 软渲染 `720x1280@20fps` |

> **典型规模月度总成本估算**：3 账号起步约 **\$21/月**；10 账号主力矩阵（含 1 台 ARM64 云手机）约 **\$79/月**；20 账号重度矩阵约 **\$152/月**。

---

### 4.2 Tier 1/2 Web 节点部署（Meta Muse / Google Gemini / 通用 Web）

在每一台独立的账号 VPS 上执行（**严格 1 台 VPS 仅部署 1 个账号**）：

```bash
cd multi-vps-hub/deploy/node-web-tier1-tier2
cp .env.example .env
chmod 600 .env
nano .env
```

按账号类型填写关键参数：
- **Meta Muse 节点**：`PLATFORM_TYPE=muse`，`TIER=tier1_rpc`，`CHROME_CLI=https://muse.ai --remote-debugging-port=9222`
- **Google Gemini 节点**：`PLATFORM_TYPE=gemini`，`TIER=tier1_rpc`，`CHROME_CLI=https://gemini.google.com --remote-debugging-port=9222`
- **通用 Web 应用节点**：`PLATFORM_TYPE=web_app`，`TIER=tier2_web`，`CHROME_CLI=https://<你的目标Web地址>`
- **东西向隧道**：
  - 推荐使用 **Headscale**（`TUNNEL_MODE=headscale`，填入控制面签发的 `HEADSCALE_URL` 与 `HEADSCALE_AUTHKEY`）；
  - 若目标 VPS 无法互通 WireGuard UDP，可切换 **`TUNNEL_MODE=frp`**（填入 `FRP_SERVER_ADDR`、`FRP_AUTH_TOKEN` 及该节点唯一的 `FRP_REMOTE_PORT`，范围 `18000–18999`，并将 `ADVERTISE_HTTP_URL=http://frps:<FRP_REMOTE_PORT>`）。

运行一键加固与启动脚本：

```bash
chmod +x bootstrap_web_node.sh
sudo ./bootstrap_web_node.sh
```

脚本自动完成：
- 创建并持久化 **2GB Swap**；
- 创建 `chmod 700` 持久化目录 `/data/profiles/${ACCOUNT_ID}` 与 `/data/workspace/${ACCOUNT_ID}`；
- **UFW 零公网入站锁死**（仅放行 SSH，不开放 3001/5800/8080/8090/9222 任何端口）；
- 接入 Headscale 时显式传递 **`--accept-routes=false --advertise-exit-node=false`**，并实时打印验证本机原生公网出口 IP；
- 启动 `node-agent` 与浏览器容器。

#### 可选可视化容器切换指南（Docker Compose Profiles）

| 场景 | 命令 | 关键说明 |
| :--- | :--- | :--- |
| **默认主力（2C4G Selkies）** | `docker compose up -d --build` | 启动 `lscr.io/linuxserver/chromium:latest`（`shm_size: "2gb"`，仅绑定 `127.0.0.1:3001` 与 CDP `127.0.0.1:9222`） |
| **切换至 Neko v3（WebRTC）** | `docker compose --profile neko up -d neko` | 启动 `ghcr.io/m1k1o/neko/chromium:latest`（`shm_size: "2gb"`，Apache-2.0，触控低延迟） |
| **1C2G 极限内存按需接管** | `.env` 设 `LOWMEM_1C2G=true`，仅接管时运行：<br>`docker compose --profile lowmem-firefox up -d lowmem-firefox` | 启动 `jlesage/firefox:latest`（`WEB_AUDIO=0`，绑定 `127.0.0.1:5800`）；登录完毕立即 `docker compose stop lowmem-firefox` 释放内存 |
| **启用 frp 主动外连隧道** | `docker compose --profile frp up -d --build` | `frpc` 主动 TLS 外连控制面 `frps`，节点完全无需任何公网入站端口 |

---

### 4.3 Tier 3 原生 Android 节点部署（ARM64 ReDroid + ws-scrcpy）

> **平台边界说明**：Tier 3（`ReDroid`）专用于运行原生 **Android APK** 应用；对于无网页版且仅提供 iOS 端的纯 iOS 应用，Linux VPS 容器无法原生运行，需通过 Web 替代方案或物理 iOS/macOS 节点中继方案承接。

#### 1. 采购前必跑内核与架构自检

`ReDroid` **不需要 `/dev/kvm` 嵌套虚拟化**，只需宿主机内核支持 `binder_linux`。首选 **ARM64（`aarch64`）4C8G VPS**（原生执行 ARM APK，零转译开销）：

```bash
uname -m                                                               # 输出 aarch64 为最优
grep -E "CONFIG_ANDROID_BINDER|CONFIG_ASHMEM" /boot/config-$(uname -r) # 检查 binder 支持
ls -l /dev/dri 2>/dev/null || echo "无物理 GPU，将自动使用 guest SwiftShader 软渲染"
```

#### 2. 一键内核预检与容器部署

```bash
cd multi-vps-hub/deploy/node-android-tier3
cp .env.example .env
chmod 600 .env
nano .env   # 设置 ACCOUNT_ID / NODE_ID / AGENT_TOKEN / TUNNEL_MODE

chmod +x bootstrap_android_node.sh
sudo ./bootstrap_android_node.sh
```

脚本自动完成：
1. 校验内核并安装 `linux-modules-extra-$(uname -r)`，加载 `binder_linux devices="binder,hwbinder,vndbinder"` 与 `ashmem_linux`（Linux 5.18+ 自动启用 `androidboot.use_memfd=true`），并分别写入 `/etc/modules-load.d/redroid.conf` 与 `/etc/modprobe.d/redroid.conf` 保证重启持久化。
2. 自动检测 `uname -m`：`aarch64` 使用 `redroid/redroid:13.0.0-arm64`；若在 `x86_64` 主机上运行则给出 `libndk` 转译指引并自动切换 `x86_64` 镜像标签。
3. 自动检测 `/dev/dri`：无物理 GPU 时强制 `REDROID_GPU_MODE=guest`（SwiftShader CPU 软渲染），预设 `720x1280`、`dpi=320`、`20fps` 兼顾流畅度与省 CPU。
4. 强制创建 4GB Swap、`chmod 700 /data/redroid/${ACCOUNT_ID}`、UFW 零公网入站锁死（ADB `127.0.0.1:5555` 与 `ws-scrcpy` `127.0.0.1:8000` 均仅监听回环地址）、`--accept-routes=false --advertise-exit-node=false` 保持本机原生 IP 出站。
5. 启动 `redroid` + `ws-scrcpy` + 含内置 `adb` 的 `node-agent`（`TIER=tier3_android`、`PLATFORM_TYPE=android_app`、`LIVE_ENGINE=redroid_ws_scrcpy`）。

#### 3. 向控制面注册 1:1 账号节点绑定

每上线一台新账号 VPS（Tier 1/2/3），在手机 App 的「设置与节点」页或通过 `curl` 向控制面注册强绑定（相同 `account_id` 或 `node_id` 重复绑定不同目标会被拒绝并返回 `409`）：

```bash
curl -X POST "https://${HUB_DOMAIN}/v1/accounts" \
  -H "Authorization: Bearer ${MOBILE_JWT}" \
  -H "Content-Type: application/json" \
  -d '{
    "account_id": "muse-us-01",
    "alias": "Muse-US-01",
    "platform": "muse",
    "tier": "tier1_rpc",
    "node_id": "vps-us-01",
    "region": "US",
    "egress_ip_masked": ".142",
    "accent_hex": "#4F46E5",
    "live_engine": "selkies"
  }'
```

---

## 5. Flutter 客户端编译指南（本地编译与 GitHub Actions 云端出 APK）

`mobile_app/` 为 100% 从零干净自研的 Flutter 3.x / Dart 3.x 客户端（仅引入 MIT / BSD / Apache-2.0 依赖，无 AGPL/GPL 传染风险），原生提供 **3-Tab 隔离舱**（Tab 1 流式对话与富媒体卡片、Tab 2 Web/ReDroid 实时触控与 Tier 3 安卓虚拟导航栏、Tab 3 `tus` 断点续传文件与作用域剪贴板）。

### 5.1 方式一：本地 Flutter 环境编译（Android APK / iOS）

前置要求：本地安装 Flutter 3.27+（Stable）与对应平台 SDK。

```bash
cd mobile_app

# 1. 拉取依赖并运行静态检查与单元测试
flutter pub get
flutter analyze
flutter test

# 2. 编译 Android Release APK
flutter build apk --release
# 产物路径：mobile_app/build/app/outputs/flutter-apk/app-release.apk

# 3. 编译 iOS 包（需 macOS + Xcode）
flutter build ios --release --no-codesign
```

### 5.2 方式二：零本地 SDK — GitHub Actions 云端自动出签名版 APK

如果本机未安装 Flutter/Android SDK，直接按本文顶部的 [📱 3 步获取并安装 Android APK 到手机](#-3-步获取并安装-android-apk-到手机github-actions-云端打包) 执行 `.\push_to_github_and_build_apk.ps1`：

1. 推送至 GitHub `main` 分支（或手动在 Actions 页面点击 **`Build Flutter Mobile Hub APK` → `Run workflow`**）。
2. 流水线自动在 Ubuntu Runner 上配置 Java 17 与 Flutter 3.27.4（Stable），保留自定义自适应桌面图标、`多VPS账号中枢` 应用名与 `hubapp://takeover` Deep-Link 配置，使用 `ANDROID_KEYSTORE_BASE64`（若未配置则自动生成并备份 `signing-keystore-backup`）完成正式签名，依次执行 `flutter pub get` → `flutter analyze` → `flutter test` → `flutter build apk --release`。
3. 构建完成后同时输出两处下载入口：
   - **GitHub Releases 直链（推荐手机浏览器直接下载）**：Release `v1.0.0-latest` 下的 `multi-vps-mobile-hub-v1.0.0.apk`
   - **Actions Artifacts**：`multi-vps-mobile-hub-release-apk`（保留 14 天）

### 5.3 客户端一键配对与 `.p12` 证书持久化连接

1. 打开手机上的 **`多VPS账号中枢`**，进入右上角 **设置与节点（Settings & Nodes）** 页面。
2. 复制 `bootstrap_control_plane.sh` 部署完成时输出的 **「手机 App 一键粘贴配对 JSON」**（或调用 `GET /v1/pairing-bundle`），点击 **`一键从剪贴板导入配对 JSON`**，控制面 URL、JWT 与 mTLS 开关会自动填好并写入手机本地 SQLite 持久化存储（下次冷启动 App 自动重连）。
3. 若控制面开启了 `CADDY_TLS_MODE=mtls`，除了可按 [3.3 节](#33-开启-caddy-双向-mtls-与手机证书导入步骤) 安装系统级证书外，也可直接在 App 设置页点击 **`.p12 客户端证书导入`** 选择 `mobile-client.p12` 并输入 `MTLS_P12_PASSWORD`，由内置 `SecurityContext` 双向认证连接。

---

## 6. 合规养号保活与 Deep-Link 人工接管操作流程

### 6.1 不可逾越的合规与安全红线声明

> 1. **严禁集成任何验证码自动打码服务、人机校验绕过脚本或反检测/反机器人对抗工具**。所有登录过期、2FA/Passkey 与人机校验必须暂停自动化并由账号本人亲手操作（**Human-in-the-Loop**）。
> 2. **严禁编写或运行任何社媒虚假互动、批量点赞、自动刷评、群发私信或垃圾自动化脚本**。
> 3. **严禁跨账号混用 IP 或跨节点自动 Failover**：每个账号永久锁定专属 VPS 原生 IP 与持久化目录，维护“同一台个人设备长期稳定使用”的自然一致性。
> 4. **作用域剪贴板严禁全局广播**：剪贴板仅允许显式针对当前选中的单个 `account_id` 推送或拉取，彻底杜绝将 A 账号敏感凭据泄漏至 B 账号 VPS。

### 6.2 合规保活状态机（6 状态自动熔断闭环）

```mermaid
stateDiagram-v2
    [*] --> ACTIVE: 1对1 固定原生 IP 与持久化 Profile 就绪
    ACTIVE --> CHECKING: 低频只读看门狗或本地时区抖动个人 AI 任务触发
    CHECKING --> ACTIVE: 会话有效 - 上报 Healthchecks 死手开关心跳
    CHECKING --> CHALLENGE_DETECTED: 检测到 401/403/429 或登录/2FA/人机校验
    CHALLENGE_DETECTED --> PAUSED_AWAITING_HUMAN: 立即熔断暂停全部定时任务 (零重试风暴)
    PAUSED_AWAITING_HUMAN --> HUMAN_TAKEOVER: 控制面签发 300s 一次性令牌并推送 Deep-Link
    HUMAN_TAKEOVER --> VERIFYING: 本人在 Tab 2 完成登录验证并点击恢复按钮
    VERIFYING --> ACTIVE: 自动以 0600 落盘刷新凭证并验证通过
    VERIFYING --> PAUSED_AWAITING_HUMAN: 校验未通过 - 保持熔断等待人工确认
```

### 6.3 四大合规保活工程要点

1. **恒定环境与持久化目录**：每台账号 VPS 锁定与物理地区匹配的 `TZ` 与 `LANG_LOCALE`，持久化挂载 `/data/profiles/<account_id>`（或 Tier 3 `/data/redroid/<account_id>`），通过 `ProfileLock` 保证 Tier 1 无头桥接与 Tier 2 可视化浏览器绝不并发写入同一目录。
2. **低频只读巡检 + 死手开关（Dead-Man's-Switch）**：`Node-Agent` 低频检查会话存活，巡检通过后向 `HEALTHCHECKS_PING_URL` 上报心跳；若 VPS 宕机或 OOM 超过阈值未上报，监控中心立即发出离线提醒。
3. **带随机抖动的真实个人 AI 日程**：仅在账号处于 `ACTIVE` 且命中目标 VPS 当地时区活跃窗口（`08:30–22:00`）时，叠加 `±30` 至 `±90` 分钟随机抖动执行真实有价值的个人知识摘要/笔记整理任务；遇到任何 `401/403/429` 立即熔断，绝不暴力重试。
4. **空闲画面自动休眠省流**：离开 Tab 2 实时画面超过 `30` 秒（`LIVE_IDLE_PAUSE_SEC=30`），手机端与 `Node-Agent` 自动触发 `stream.pause` 停止视频软编码推送，保持浏览器/安卓后台会话在线同时将 VPS CPU 占用降回极低水平。

### 6.4 Deep-Link 3 秒人工接管标准作业流程（SOP）

1. **自动熔断与告警推送**：当某台 VPS 检测到登录过期或人机校验时，`AccountWatchdog` 立即切换至 `PAUSED_AWAITING_HUMAN`，控制面自动签发有效期 **300 秒、单次消费** 的接管令牌，并通过 **Bark（iOS）** 或 **ntfy（Android）** 向手机发送高优通知（附带 Deep-Link：`hubapp://takeover?account=<account_id>&token=<one_time_token>`）。
2. **一键直达接管画面**：用户点击手机通知栏提醒，Flutter 客户端通过 `app_links` 自动唤醒并**直接跳转至该账号的 Tab 2 实时画面**（顶部醒目显示「人工接管模式」横幅，Tier 3 节点同步呈现底部 `Back / Home / Recents / APK 推送` 虚拟导航栏）。
3. **本人操作完成验证**：用户通过手机触控或软键盘在云端浏览器（Selkies/Neko/Firefox）或云端安卓（ReDroid/ws-scrcpy）中亲手完成登录、2FA 确认或人机验证。
4. **一键刷新凭证并恢复保活**：操作完成后，点击 Tab 2 顶部的 **`已完成登录/验证，刷新凭证恢复保活`** 按钮（发送 `takeover.complete` 帧）：
   - `Node-Agent` 通过本机回环 CDP（`127.0.0.1:9222`）抽取刷新后的会话凭证并以 `chmod 0600` 安全写盘；
   - 状态机经 `VERIFYING` 校验通过后恢复 `ACTIVE`（若为 1C2G 按需接管节点，同步关闭临时 Firefox 释放内存）；
   - 整个过程无需手动切换系统 VPN，也不泄露任何凭证到其他 VPS 节点。
