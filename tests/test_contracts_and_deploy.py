"""Cross-language wire-protocol parity, static Dart audit, CI, deploy, and compliance tests."""

from __future__ import annotations

import os
import re
import subprocess
import tomllib
import xml.etree.ElementTree as ET
from pathlib import Path

from backend.shared.protocol import (
    AccountHealthState,
    AccountNodeSummary,
    ERROR_INVALID_SCOPE,
    ERROR_NODE_OFFLINE_STICKY_PINNED,
    FileEntry,
    LiveEngineType,
    MuxFrame,
    MuxFrameType,
    PlatformType,
    TakeoverTokenResponse,
    TierType,
)

REPO_ROOT = Path(__file__).resolve().parent.parent
MOBILE_DIR = REPO_ROOT / "mobile_app"
DEPLOY_DIR = REPO_ROOT / "deploy"
CI_WORKFLOW = REPO_ROOT / ".github" / "workflows" / "build_mobile.yml"

BANNED_COMPLIANCE_TERMS = (
    "patchright",
    "camoufox",
    "2captcha",
    "capsolver",
    "cloakbrowser",
)


def _strip_dart_comments_and_strings(source: str) -> str:
    """Strip Dart line/block comments and single/double/triple/raw string literals for delimiter checking."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        nxt = source[i + 1] if i + 1 < n else ""

        # Line comment //
        if ch == "/" and nxt == "/":
            i += 2
            while i < n and source[i] != "\n":
                i += 1
            continue

        # Block comment /* ... */ (Dart supports nested block comments)
        if ch == "/" and nxt == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if source[i : i + 2] == "/*":
                    depth += 1
                    i += 2
                elif source[i : i + 2] == "*/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue

        # Raw string r'...' / r"..." / r'''...''' / r"""..."""
        if ch == "r" and nxt in ("'", '"') and (i == 0 or not (source[i - 1].isalnum() or source[i - 1] == "_")):
            quote = nxt
            if source[i + 1 : i + 4] == quote * 3:
                end_tok = quote * 3
                i += 4
                end_idx = source.find(end_tok, i)
                i = n if end_idx == -1 else end_idx + 3
            else:
                i += 2
                while i < n and source[i] != quote:
                    i += 1
                i += 1
            continue

        # Regular or triple-quoted string literals
        if ch in ("'", '"'):
            if source[i : i + 3] == ch * 3:
                end_tok = ch * 3
                i += 3
                while i < n:
                    if source[i] == "\\":
                        i += 2
                        continue
                    if source[i : i + 3] == end_tok:
                        i += 3
                        break
                    i += 1
            else:
                quote = ch
                i += 1
                while i < n:
                    if source[i] == "\\":
                        i += 2
                        continue
                    if source[i] == quote:
                        i += 1
                        break
                    i += 1
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def _check_balanced_delimiters(source: str, file_label: str) -> None:
    cleaned = _strip_dart_comments_and_strings(source)
    pairs = {"}": "{", ")": "(", "]": "["}
    stack: list[str] = []
    for ch in cleaned:
        if ch in "{([":
            stack.append(ch)
        elif ch in "})]":
            assert stack and stack[-1] == pairs[ch], (
                f"Unbalanced delimiter '{ch}' in {file_label}; stack tail={stack[-5:]}"
            )
            stack.pop()
    assert not stack, f"Unclosed delimiters in {file_label}: {stack}"


def _parse_pubspec_packages(pubspec_text: str) -> tuple[str, set[str]]:
    pkg_name_match = re.search(r"^name:\s*([A-Za-z0-9_]+)", pubspec_text, flags=re.MULTILINE)
    assert pkg_name_match is not None, "pubspec.yaml missing package name"
    pkg_name = pkg_name_match.group(1)

    deps: set[str] = {pkg_name, "flutter", "flutter_test"}
    in_deps_section = False
    for raw_line in pubspec_text.splitlines():
        if re.match(r"^(dependencies|dev_dependencies):\s*$", raw_line):
            in_deps_section = True
            continue
        if raw_line and not raw_line.startswith(" ") and not raw_line.startswith("#"):
            in_deps_section = False
            continue
        if in_deps_section:
            m = re.match(r"^  ([a-zA-Z0-9_]+)\s*:", raw_line)
            if m:
                deps.add(m.group(1))
    return pkg_name, deps


# ---------------------------------------------------------------------------
# 1. Exact Cross-Language Wire-Protocol Parity (Python <-> Dart)
# ---------------------------------------------------------------------------
def test_cross_language_wire_protocol_parity() -> None:
    dart_protocol_path = MOBILE_DIR / "lib" / "models" / "protocol.dart"
    assert dart_protocol_path.is_file()
    dart_src = dart_protocol_path.read_text(encoding="utf-8")

    # Every frozen enum wire value in Python must appear verbatim in protocol.dart
    for enum_cls in (
        PlatformType,
        TierType,
        AccountHealthState,
        LiveEngineType,
        MuxFrameType,
    ):
        for member in enum_cls:
            wire_val = member.value
            assert f"'{wire_val}'" in dart_src or f'"{wire_val}"' in dart_src, (
                f"Missing enum wire value {enum_cls.__name__}.{member.name}='{wire_val}' in protocol.dart"
            )

    # Every frozen Pydantic model JSON field must appear verbatim in protocol.dart
    for model_cls in (
        AccountNodeSummary,
        MuxFrame,
        FileEntry,
        TakeoverTokenResponse,
    ):
        for field_name in model_cls.model_fields:
            assert f"'{field_name}'" in dart_src or f'"{field_name}"' in dart_src, (
                f"Missing JSON field '{field_name}' from {model_cls.__name__} in protocol.dart"
            )

    # Frozen error codes
    for err_code in (ERROR_NODE_OFFLINE_STICKY_PINNED, ERROR_INVALID_SCOPE):
        assert err_code in dart_src, f"Missing error constant '{err_code}' in protocol.dart"


# ---------------------------------------------------------------------------
# 2. Static Dart Audit (Imports, Delimiters, Tier 3 Android Nav & Deep-Link)
# ---------------------------------------------------------------------------
def test_static_dart_audit_imports_delimiters_and_features() -> None:
    pubspec_path = MOBILE_DIR / "pubspec.yaml"
    assert pubspec_path.is_file()
    pkg_name, allowed_pkgs = _parse_pubspec_packages(pubspec_path.read_text(encoding="utf-8"))

    dart_files = sorted(MOBILE_DIR.glob("lib/**/*.dart")) + sorted(MOBILE_DIR.glob("test/**/*.dart"))
    assert len(dart_files) >= 15, f"Expected all 15 Dart files (including mtls_client_factory.dart), found {len(dart_files)}"
    assert (MOBILE_DIR / "lib" / "data" / "mtls_client_factory.dart").is_file()

    import_re = re.compile(r"^\s*(?:import|export)\s+['\"]([^'\"]+)['\"]", flags=re.MULTILINE)

    for dart_file in dart_files:
        text = dart_file.read_text(encoding="utf-8")
        rel_label = str(dart_file.relative_to(REPO_ROOT))
        _check_balanced_delimiters(text, rel_label)

        for uri in import_re.findall(text):
            if uri.startswith("dart:"):
                continue
            if uri.startswith("package:"):
                rest = uri[len("package:") :]
                pkg, _, inner = rest.partition("/")
                assert pkg in allowed_pkgs, (
                    f"Undeclared package import '{uri}' in {rel_label} (pubspec packages: {sorted(allowed_pkgs)})"
                )
                if pkg == pkg_name:
                    target = MOBILE_DIR / "lib" / inner
                    assert target.is_file(), f"Broken self-package import '{uri}' in {rel_label}"
            else:
                target = (dart_file.parent / uri).resolve()
                assert target.is_file(), f"Broken relative import '{uri}' in {rel_label} -> {target}"

    # Verify Tier 3 Android Virtual Nav Bar & control events in live_screen_tab.dart
    live_tab = (MOBILE_DIR / "lib" / "ui" / "tabs" / "live_screen_tab.dart").read_text(encoding="utf-8")
    for required_token in (
        "TierType.tier3Android",
        "android_nav",
        "'BACK'",
        "'HOME'",
        "'RECENTS'",
        "apk_install",
        "completeHumanTakeover",
        "android_virtual_nav_bar",
    ):
        assert required_token in live_tab, f"live_screen_tab.dart missing '{required_token}'"

    # Verify hubapp://takeover deep-link handling in main.dart, protocol.dart, and AndroidManifest.xml
    main_dart = (MOBILE_DIR / "lib" / "main.dart").read_text(encoding="utf-8")
    assert "package:app_links/app_links.dart" in main_dart
    assert "handleDeepLink" in main_dart
    assert "hubapp://takeover" in main_dart

    manifest_path = MOBILE_DIR / "android" / "app" / "src" / "main" / "AndroidManifest.xml"
    assert manifest_path.is_file()
    manifest = manifest_path.read_text(encoding="utf-8")
    assert 'android:scheme="hubapp"' in manifest
    assert 'android:host="takeover"' in manifest
    assert 'android:label="多VPS账号中枢"' in manifest
    assert 'android:roundIcon="@mipmap/ic_launcher_round"' in manifest

    # Verify adaptive vector launcher icon XMLs exist & parse cleanly as valid XML
    res_dir = MOBILE_DIR / "android" / "app" / "src" / "main" / "res"
    required_xmls = [
        manifest_path,
        res_dir / "mipmap-anydpi-v26" / "ic_launcher.xml",
        res_dir / "mipmap-anydpi-v26" / "ic_launcher_round.xml",
        res_dir / "drawable" / "ic_launcher_background.xml",
        res_dir / "drawable" / "ic_launcher_foreground.xml",
    ]
    for xml_path in required_xmls:
        assert xml_path.is_file(), f"Missing Android resource XML: {xml_path}"
        root = ET.parse(xml_path).getroot()
        assert root is not None

    # Verify mtls_client_factory.dart PKCS#12 SecurityContext & fallback wiring
    mtls_factory = (MOBILE_DIR / "lib" / "data" / "mtls_client_factory.dart").read_text(encoding="utf-8")
    for token in ("MtlsClientFactory", "SecurityContext", "IOClient", "IOWebSocketChannel.connect"):
        assert token in mtls_factory, f"mtls_client_factory.dart missing '{token}'"

    # Verify local_cache_db.dart defines app_settings in BOTH onCreate and onOpen
    local_cache = (MOBILE_DIR / "lib" / "data" / "local_cache_db.dart").read_text(encoding="utf-8")
    assert "loadSetting(" in local_cache and "saveSetting(" in local_cache
    assert local_cache.count("CREATE TABLE IF NOT EXISTS app_settings") >= 2, (
        "SqliteLocalCacheDb must create app_settings in both onCreate and onOpen"
    )

    # Verify hub_providers.dart handles replayed chat.send, stream.ready states, pairing JSON & config persistence
    hub_providers = (MOBILE_DIR / "lib" / "state" / "hub_providers.dart").read_text(encoding="utf-8")
    for token in (
        "case MuxFrameType.chatSend:",
        "_handleChatSendFrame",
        "frame.payload['paused'] == true",
        "frame.payload['sleeping'] == true",
        "isStreaming: active",
        "importPairingJson",
        "exportPairingJson",
        "clientP12Path",
        "hub_connection_config",
    ):
        assert token in hub_providers, f"hub_providers.dart missing '{token}'"


# ---------------------------------------------------------------------------
# 3. GitHub Actions Flutter CI Workflow
# ---------------------------------------------------------------------------
def test_github_actions_flutter_ci_workflow() -> None:
    assert CI_WORKFLOW.is_file(), f"Missing CI workflow {CI_WORKFLOW}"
    wf = CI_WORKFLOW.read_text(encoding="utf-8")
    for cmd in (
        "contents: write",
        "android/app/src/main/res",
        "AndroidManifest.xml",
        "ANDROID_KEYSTORE_BASE64",
        "keytool -genkeypair",
        "key.properties",
        "signing-keystore-backup",
        "flutter pub get",
        "flutter analyze",
        "flutter test",
        "flutter build apk --release",
        "multi-vps-mobile-hub-v1.0.0.apk",
        "actions/upload-artifact",
        "softprops/action-gh-release",
    ):
        assert cmd in wf, f"CI workflow missing '{cmd}'"


# ---------------------------------------------------------------------------
# 4. Turnkey Deployment Stack & README Verification
# ---------------------------------------------------------------------------
def test_deploy_control_plane_web_and_android_configs() -> None:
    # --- Control Plane ---
    cp_dir = DEPLOY_DIR / "control-plane"
    caddyfile = (cp_dir / "Caddyfile").read_text(encoding="utf-8")
    for token in (
        "tls1.3",
        "client_auth",
        "X-Client-Cert-DN",
        "/v1/mobile/mux",
        "/v1/pairing-bundle",
        "/v1/proxy/*",
        "/v1/agent/stream*",
        "100.64.0.0/10",
    ):
        assert token in caddyfile, f"Caddyfile missing '{token}'"

    cp_boot = (cp_dir / "bootstrap_control_plane.sh").read_text(encoding="utf-8")
    for token in ("control_plane_url", "jwt_token", "mtls_enabled", "mobile-pairing.json"):
        assert token in cp_boot, f"bootstrap_control_plane.sh missing 1-paste pairing token '{token}'"

    cp_compose = (cp_dir / "docker-compose.yml").read_text(encoding="utf-8")
    for svc in ("caddy:", "control-plane:", "headscale:", "frps:", "uptime-kuma:", "ntfy:", "bark-server:"):
        assert svc in cp_compose, f"Control Plane docker-compose missing service '{svc}'"

    assert (cp_dir / "Dockerfile.cp").is_file()
    assert (cp_dir / "bootstrap_control_plane.sh").is_file()
    tomllib.loads((cp_dir / "frps.toml").read_text(encoding="utf-8"))

    # --- Tier 1/2 Web Node ---
    web_dir = DEPLOY_DIR / "node-web-tier1-tier2"
    web_compose = (web_dir / "docker-compose.yml").read_text(encoding="utf-8")
    for token in (
        'shm_size: "2gb"',
        "lscr.io/linuxserver/chromium",
        "m1k1o/neko",
        "jlesage/firefox",
        "WEB_AUDIO=0",
        "127.0.0.1:3001:3001",
    ):
        assert token in web_compose, f"Web Node docker-compose missing '{token}'"

    web_boot = (web_dir / "bootstrap_web_node.sh").read_text(encoding="utf-8")
    for token in (
        "ufw default deny incoming",
        "--advertise-exit-node=false",
        "--accept-routes=false",
        "/swapfile",
        "chmod 700",
    ):
        assert token in web_boot, f"bootstrap_web_node.sh missing '{token}'"
    tomllib.loads((web_dir / "frpc.toml").read_text(encoding="utf-8"))

    # --- Tier 3 Native Android ReDroid Node ---
    and_dir = DEPLOY_DIR / "node-android-tier3"
    and_compose = (and_dir / "docker-compose.yml").read_text(encoding="utf-8")
    for token in (
        "redroid/redroid",
        "ws-scrcpy",
        "127.0.0.1:5555:5555",
        "127.0.0.1:8000:8000",
        "TIER=tier3_android",
        "PLATFORM_TYPE=android_app",
        "LIVE_ENGINE=redroid_ws_scrcpy",
        "androidboot.redroid_width=720",
        "androidboot.redroid_height=1280",
        "androidboot.redroid_gpu_mode=",
    ):
        assert token in and_compose, f"Android Node docker-compose missing '{token}'"

    and_boot = (and_dir / "bootstrap_android_node.sh").read_text(encoding="utf-8")
    for token in (
        "CONFIG_ANDROID_BINDER",
        "ashmem",
        "binder_linux",
        "uname -m",
        "/dev/dri",
        "ufw default deny incoming",
        "--advertise-exit-node=false",
    ):
        assert token in and_boot, f"bootstrap_android_node.sh missing '{token}'"
    tomllib.loads((and_dir / "frpc.toml").read_text(encoding="utf-8"))

    # --- README.md exists and escapes literal $ prices outside code fences ---
    readme = (REPO_ROOT / "README.md").read_text(encoding="utf-8")
    assert "pytest" in readme
    assert "ReDroid" in readme
    in_code = False
    unescaped_prices: list[str] = []
    for idx, line in enumerate(readme.splitlines(), start=1):
        if line.strip().startswith("```"):
            in_code = not in_code
            continue
        if not in_code and re.search(r"(?<!\\)\$\d", line):
            unescaped_prices.append(f"L{idx}: {line}")
    assert not unescaped_prices, f"Unescaped $ prices in README.md: {unescaped_prices}"


# ---------------------------------------------------------------------------
# 4b. Git Readiness (.gitignore & PowerShell 5.1 Push Helper AST Parse)
# ---------------------------------------------------------------------------
def test_gitignore_and_powershell_push_helper() -> None:
    gitignore_path = REPO_ROOT / ".gitignore"
    assert gitignore_path.is_file()
    gi = gitignore_path.read_text(encoding="utf-8")
    for pattern in (
        "__pycache__/",
        ".pytest_cache/",
        "*.db",
        ".env",
        "*.p12",
        "*.jks",
        "deploy/**/certs/private/",
        "mobile_app/.dart_tool/",
        "mobile_app/build/",
    ):
        assert pattern in gi, f".gitignore missing '{pattern}'"

    ps1_path = REPO_ROOT / "push_to_github_and_build_apk.ps1"
    assert ps1_path.is_file()
    ps1_text = ps1_path.read_text(encoding="utf-8")
    for token in (
        "RepoUrl",
        "git status --porcelain",
        "git push -u origin",
        "build_mobile.yml",
        "/releases/latest",
        "multi-vps-mobile-hub-v1.0.0.apk",
    ):
        assert token in ps1_text, f"push_to_github_and_build_apk.ps1 missing '{token}'"

    if os.name == "nt":
        escaped_path = str(ps1_path).replace("'", "''")
        parse_cmd = (
            "$t=$null; $e=$null; "
            f"[void][System.Management.Automation.Language.Parser]::ParseFile('{escaped_path}', [ref]$t, [ref]$e); "
            "if ($e -and $e.Count -gt 0) { $e | ForEach-Object { Write-Error $_.ToString() }; exit 1 }"
        )
        proc = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", parse_cmd],
            capture_output=True,
            text=True,
            timeout=15,
        )
        assert proc.returncode == 0, f"PowerShell 5.1 parse error: {proc.stderr or proc.stdout}"


# ---------------------------------------------------------------------------
# 5. Repo-Wide Compliance Scan (Zero Banned Anti-Bot / CAPTCHA-Bypass Tools)
# ---------------------------------------------------------------------------
def test_repo_wide_compliance_scan_zero_banned_tools() -> None:
    scan_roots = (
        REPO_ROOT / "backend",
        REPO_ROOT / "mobile_app",
        REPO_ROOT / "deploy",
        REPO_ROOT / ".github",
        REPO_ROOT / "requirements.txt",
        REPO_ROOT / "pyproject.toml",
        REPO_ROOT / ".gitignore",
        REPO_ROOT / "push_to_github_and_build_apk.ps1",
    )
    pattern = re.compile("|".join(re.escape(term) for term in BANNED_COMPLIANCE_TERMS), flags=re.IGNORECASE)
    violations: list[str] = []

    for root in scan_roots:
        files = [root] if root.is_file() else [p for p in root.rglob("*") if p.is_file()]
        for path in files:
            if "__pycache__" in path.parts or ".pytest_cache" in path.parts:
                continue
            try:
                content = path.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                continue
            for line_no, line in enumerate(content.splitlines(), start=1):
                m = pattern.search(line)
                if m:
                    rel = path.relative_to(REPO_ROOT)
                    violations.append(f"{rel}:{line_no} matched '{m.group(0)}'")

    assert not violations, "Banned anti-bot / CAPTCHA-bypass references found:\n" + "\n".join(violations)
