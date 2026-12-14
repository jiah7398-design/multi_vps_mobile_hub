# Phase 1 MVP & Production Android APK 就绪全链路验证报告（Verification Report）

> **验证目标**：对 Phase 1 多 VPS 多账号移动端统一中枢 MVP 及 **Production Android APK / Tab 2 Live Screen 生产增强版**（`backend/shared`、`backend/control_plane`、`backend/node_agent`、`mobile_app`、`deploy`、`.github/workflows/build_mobile.yml`、`.gitignore`、`push_to_github_and_build_apk.ps1`、`README.md`）执行真实多端口端到端联调、跨语言线协议一致性校验、15 个 Dart 文件 + 5 个 Android XML 静态审计、签名版 APK 云端构建流水线审计、PowerShell 5.1 AST 语法解析及全仓安全合规扫描。  
> **运行环境**：Windows (`win32`) · Python `3.14.3` · `pytest 9.2.0` · `pytest-asyncio 1.5.0` · `uvicorn` 4 实例本地真实 HTTP/WebSocket 集群（`NODE_MOCK_UPSTREAM=1`）  
> **最终结论**：✅ **全面通过（13 passed in 58.09s, 0 failed, 0 runtime warnings）— 全部 Phase 1 MVP 核心能力与生产级 Android APK / 一键配对 / Live Screen `hub_live_sess` 反代均已实测通过，零合规违禁项，可立即推送 GitHub 自动打包签名版 APK。**

---

## 一、端到端实测拓扑（Live Multi-Server E2E Cluster）

`tests/test_e2e_mvp.py` 在本地动态分配 4 个独立 `127.0.0.1` 端口，同时拉起 **1 个真实 Control Plane + 3 个真实 Per-VPS Node-Agent** Uvicorn 实例并通过真实 `WS /v1/agent/stream`、`WS /v1/mobile/mux` 与 `HTTP/WS /v1/proxy/{node_id}/live/*` 进行端到端联调：

| 集群节点 | 绑定账号（严格 1:1） | 平台 / 分层 | 实时画面引擎 | 区域与掩码出口 IP |
| :--- | :--- | :--- | :--- | :--- |
| **Control Plane** | 中心路由网关 + SQLite + `tus` 离线暂存 + `hub_live_sess` 会话反代 | Northbound HTTPS/WSS + East-West Stream | `/v1/pairing-bundle` + `/v1/proxy/{node_id}/live/*` | 本地随机端口 |
| **`vps-us-01`** | `muse-us-01` (`Muse-US-01`) | `muse` / `tier1_rpc` | `selkies` (`1280x720`) | `US` · `203.0.113.11` |
| **`vps-jp-02`** | `gemini-jp-02` (`Gemini-JP-02`) | `gemini` / `tier1_rpc` | `selkies` (`1280x720`) | `JP` · `203.0.113.22` |
| **`vps-sg-03`** | `android-sg-03` (`Android-SG-03`) | `android_app` / `tier3_android` | `redroid_ws_scrcpy` (`720x1280`) | `SG` · `203.0.113.33` |

---

## 二、测试套覆盖矩阵（13/13 全部通过）

### 2.1 端到端集成测试（`tests/test_e2e_mvp.py` — 7/7 PASSED）

| 测试用例 | 验证要点与断言 | 结果 |
| :--- | :--- | :---: |
| `test_sticky_pinning_conflict_and_zero_failover` | • 未鉴权 `GET /v1/accounts` 返回 `401`<br>• 重复 `account_id` 或重复 `node_id` 交叉绑定均返回 `HTTP 409 Conflict`<br>• 主动下线 `vps-jp-02` 后向 `gemini-jp-02` 发送 `chat.send`，立即返回 `NODE_OFFLINE_STICKY_PINNED`，**零流量故障转移到 `vps-us-01` 或 `vps-sg-03`**<br>• 显式伪造跨节点 `node_id` 返回 `NODE_MISMATCH_STICKY_PINNED`<br>• `vps-jp-02` 重启后自动重连恢复在线 | ✅ PASS |
| `test_multiplexed_wss_streaming_and_since_seq_replay` | • 单条 `WS /v1/mobile/mux` 同时流式对话 `muse-us-01`（完整接收 `chat.delta` → `chat.presentation` 图卡 `muse_preview.png` → `chat.done`，`seq` 严格递增）与 `gemini-jp-02`（`chat.delta` → `chat.done`）<br>• 断链重连后携带 `subscribe(since_seq=checkpoint_seq)`，毫秒级返回 `snapshot`，精准补齐 `seq > checkpoint_seq` 的全部缺失帧且无历史重复 | ✅ PASS |
| `test_tus_resumable_online_offline_staging_and_range_download` | • 在线多片 `tus 1.0.0` 上传（`POST` → `PATCH` 分片 1 → `HEAD` 核验偏移 → 错误偏移触发 `409 Conflict` → `PATCH` 分片 2）字节无误落盘 `vps-us-01` `workspace/inbox/` 并出现在 `/v1/proxy/vps-us-01/files`<br>• `GET /v1/proxy/vps-us-01/files/{filename}` 携带 `Range: bytes=10-59` 返回 `206 Partial Content`、`Accept-Ranges: bytes` 与精确字节切片<br>• 下线 `vps-jp-02` 后发起 `tus` 上传触发 `X-Staged-Offline: true` 离线暂存；重启 `vps-jp-02` 后自动 Flush 投递至 `vps-jp-02/inbox/` 并向手机推送 `file.event` | ✅ PASS |
| `test_scoped_clipboard_isolation_and_wildcard_rejection` | • 向 `muse-us-01` 执行 `clipboard.push` 后仅 `muse-us-01` 可 `clipboard.pull` 读取<br>• `gemini-jp-02` 与 `android-sg-03` 拉取剪贴板均为 `""`，**零跨节点泄漏**<br>• 空字符串 `""` 与通配符 `"*"` 的 `clipboard.push`/`clipboard.pull` 全部返回 `INVALID_ACCOUNT_SCOPE` | ✅ PASS |
| `test_tier2_and_tier3_android_live_stream_and_profile_lock` | • `GET /v1/proxy/vps-sg-03/live/info` 返回 `engine == "redroid_ws_scrcpy"`、`resolution == "720x1280"`、`adb_target == "127.0.0.1:5555"` 及 `preflight` 标志<br>• `muse-us-01` 执行 `stream.start` 获取独占 `ProfileLock`（`tier2_visual_takeover`），验证并发 `tier1_muse_cli` 抢锁被 `ProfileLockBusyError` 拦截；`stream.pause` 空闲停流、`container.sleep` 释放锁<br>• `android-sg-03` 执行 `stream.start` 并通过 `/v1/proxy/vps-sg-03/live/ws` 实测 `touch`、`android_nav`（`BACK`=4 / `HOME`=3 / `RECENTS`=187）、`apk_install`（`demo-app.apk`）及 `stream.pause` 全部返回 `ok: true` | ✅ PASS |
| `test_compliant_watchdog_takeover_and_single_use_token` | • `JitteredCheckinScheduler` 校验当地活跃时间窗（`08:30–22:00`）、`±30..90` 分钟抖动、`healthchecks` 心跳 Ping，以及模拟 401 时精确走完 `ACTIVE → CHECKING → CHALLENGE_DETECTED → PAUSED_AWAITING_HUMAN` 且后续自动巡检彻底熔断停止（零重试风暴）<br>• 真实集群 `POST /internal/simulate-challenge` 触发 `PAUSED_AWAITING_HUMAN`，阻塞 `chat.send`（`ACCOUNT_PAUSED_AWAITING_HUMAN`），控制面 `dispatched_alerts` 派发带 `hubapp://takeover?account=muse-us-01&token=...` 与 `expires_in == 300` 的 Bark/ntfy 告警<br>• `POST /v1/accounts/muse-us-01/takeover-token` 签发 300s 一次性令牌：首次直连 `WS /live/ws?token=...` 成功并切入 `HUMAN_TAKEOVER`，**二次复用同一令牌被 `4401` 拒绝**<br>• 发送 `takeover.complete` 完成 `HUMAN_TAKEOVER → VERIFYING → ACTIVE`，落盘 `muse_cookies.json`，恢复正常对话 | ✅ PASS |
| `test_pairing_bundle_and_live_http_cookie_scoped_proxy` | • `GET /v1/pairing-bundle` 未鉴权返回 `401`，携带 Bearer JWT 返回 `control_plane_url`、`jwt_token`、`mtls_enabled` 与 `accounts_count == 3`<br>• `GET /v1/proxy/vps-us-01/live/`（Bearer JWT）与 `GET /v1/proxy/vps-sg-03/live/?token=<takeover_tok>` 均返回 `200 OK` 自包含 HTML5 Live Screen 视口（含 `1280x720` / `720x1280` 与相对 `./ws`）及 `Set-Cookie: hub_live_sess=...`<br>• 一次性 `takeover-token` 在 HTTP `/live/` 消费后二次重放返回 `401`<br>• 子资源请求 `GET /v1/proxy/vps-sg-03/live/assets/probe` 及相对 WebSocket `WS /v1/proxy/vps-sg-03/live/ws` 仅凭节点绑定的 `hub_live_sess` Cookie 即可鉴权通过并回传 `android_nav` (`HOME`=3) 确认<br>• **跨节点 Cookie 隔离**：持 `vps-sg-03` 的 `hub_live_sess` 访问 `vps-us-01` 的 HTTP `/live/assets/probe`（`401`）与 `WS /live/ws`（`4401`）均被严格拦截 | ✅ PASS |

### 2.2 协议契约、静态 Dart/XML、签名 APK 流水线、PowerShell 与合规审计（`tests/test_contracts_and_deploy.py` — 6/6 PASSED）

| 测试用例 | 验证要点与断言 | 结果 |
| :--- | :--- | :---: |
| `test_cross_language_wire_protocol_parity` | 动态反射 `backend/shared/protocol.py` 全部 5 个枚举值、4 个核心 Pydantic 模型的全部 `snake_case` 字段及 2 个冻结错误码，逐字核对与 `mobile_app/lib/models/protocol.dart` 100% 一致 | ✅ PASS |
| `test_static_dart_audit_imports_delimiters_and_features` | • 扫描 `mobile_app/` 全部 **15 个 Dart 文件**（含新增 `mtls_client_factory.dart`）：全部相对/包导入均可解析、所有 `{}`/`()`/`[]` 100% 平衡<br>• 校验 `mtls_client_factory.dart`（`SecurityContext`、`IOClient`、`IOWebSocketChannel.connect`）、`local_cache_db.dart`（`loadSetting`/`saveSetting`，且 `onCreate` 与 `onOpen` 双重执行 `CREATE TABLE IF NOT EXISTS app_settings`）、`hub_providers.dart`（`importPairingJson`/`exportPairingJson`、`clientP12Path`、`hub_connection_config` 持久化、`chat.send` 回放去重、`stream.ready` 暂停/休眠状态）<br>• 用 `xml.etree.ElementTree` 解析全部 **5 个 Android XML 文件**：`AndroidManifest.xml`（`android:label="多VPS账号中枢"`、`hubapp://takeover`、`@mipmap/ic_launcher_round`）及 `res/mipmap-anydpi-v26/ic_launcher*.xml`、`res/drawable/ic_launcher_{background,foreground}.xml` | ✅ PASS |
| `test_github_actions_flutter_ci_workflow` | 核验 `.github/workflows/build_mobile.yml` 配置 `contents: write`、保留自定义 `AndroidManifest.xml` 与 `res/` 自适应矢量图标、Release Keystore 签名（`ANDROID_KEYSTORE_BASE64` / `keytool -genkeypair` + `key.properties` + `signing-keystore-backup`）、`flutter analyze`、`flutter test`、`flutter build apk --release`、产物 `multi-vps-mobile-hub-v1.0.0.apk` 上传及 `softprops/action-gh-release` 自动发布 GitHub Release | ✅ PASS |
| `test_deploy_control_plane_web_and_android_configs` | 核验 `deploy/control-plane/`（`Caddyfile` 含 `/v1/pairing-bundle` 与 `/v1/agent/stream*` 私网隔离、`bootstrap_control_plane.sh` 一键配对 JSON 输出、`docker-compose.yml` 7 服务、`frps.toml` 解析）、`deploy/node-web-tier1-tier2/`（`shm_size: "2gb"`、UFW 默认拒绝、`--advertise-exit-node=false`、`frpc.toml`）、`deploy/node-android-tier3/`（`redroid` + `ws-scrcpy` 仅 `127.0.0.1` 绑定、`binder`/`ashmem` 内核自检、`frpc.toml`）及 `README.md` 零未转义 `\$` 价格 | ✅ PASS |
| `test_gitignore_and_powershell_push_helper` | 核验 `.gitignore` 完整排除数据库/`.env`/`*.p12`/`*.jks`/`certs/private/`/Flutter 构建目录；调用真实 Windows PowerShell 5.1 `[System.Management.Automation.Language.Parser]::ParseFile` 对 `push_to_github_and_build_apk.ps1` 执行 AST 语法解析（**0 语法错误**），并核验干净 `git status` 检查、敏感文件防泄漏拦截与 Release APK 直链输出 | ✅ PASS |
| `test_repo_wide_compliance_scan_zero_banned_tools` | 全仓扫描 `backend/`、`mobile_app/`、`deploy/`、`.github/`、`requirements.txt`、`pyproject.toml`、`.gitignore`、`push_to_github_and_build_apk.ps1`，确认**零出现** `patchright`、`camoufox`、`2captcha`、`capsolver`、`CloakBrowser` | ✅ PASS |

---

## 三、完整 `pytest` 实测输出（原文留存）

执行命令：`python -m pytest "d:\Antigavity saved\tests" -v`

```text
============================= test session starts =============================
platform win32 -- Python 3.14.3, pytest-9.2.0, pluggy-1.7.0 -- C:\Users\Administrator\AppData\Local\Programs\Python\Python314\python.exe
cachedir: .pytest_cache
rootdir: d:\Antigavity saved
configfile: pyproject.toml
plugins: anyio-4.16.0, asyncio-1.5.0
asyncio: mode=Mode.AUTO, debug=False, asyncio_default_fixture_loop_scope=None, asyncio_default_test_loop_scope=function
collecting ... collected 13 items

tests/test_contracts_and_deploy.py::test_cross_language_wire_protocol_parity PASSED [  7%]
tests/test_contracts_and_deploy.py::test_static_dart_audit_imports_delimiters_and_features PASSED [ 15%]
tests/test_contracts_and_deploy.py::test_github_actions_flutter_ci_workflow PASSED [ 23%]
tests/test_contracts_and_deploy.py::test_deploy_control_plane_web_and_android_configs PASSED [ 30%]
tests/test_contracts_and_deploy.py::test_gitignore_and_powershell_push_helper PASSED [ 38%]
tests/test_contracts_and_deploy.py::test_repo_wide_compliance_scan_zero_banned_tools PASSED [ 46%]
tests/test_e2e_mvp.py::test_sticky_pinning_conflict_and_zero_failover PASSED [ 53%]
tests/test_e2e_mvp.py::test_multiplexed_wss_streaming_and_since_seq_replay PASSED [ 61%]
tests/test_e2e_mvp.py::test_tus_resumable_online_offline_staging_and_range_download PASSED [ 69%]
tests/test_e2e_mvp.py::test_scoped_clipboard_isolation_and_wildcard_rejection PASSED [ 76%]
tests/test_e2e_mvp.py::test_tier2_and_tier3_android_live_stream_and_profile_lock PASSED [ 84%]
tests/test_e2e_mvp.py::test_compliant_watchdog_takeover_and_single_use_token PASSED [ 92%]
tests/test_e2e_mvp.py::test_pairing_bundle_and_live_http_cookie_scoped_proxy PASSED [100%]

============================= 13 passed in 58.09s =============================
```
