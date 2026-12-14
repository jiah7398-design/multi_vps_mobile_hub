import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';

/// Settings & Node Administration screen:
/// 1. Northbound Control Plane HTTPS/WSS + JWT + Client `.p12` mTLS pairing + 1-paste Pairing JSON.
/// 2. 1:1 Account <-> VPS Node registration (`POST /v1/accounts` with 409 conflict guardrail).
/// 3. Compliance Jittered Keep-Alive schedule configuration (zero anti-bot/CAPTCHA bypass).
class SettingsNodesScreen extends ConsumerStatefulWidget {
  const SettingsNodesScreen({super.key});

  @override
  ConsumerState<SettingsNodesScreen> createState() =>
      _SettingsNodesScreenState();
}

class _SettingsNodesScreenState extends ConsumerState<SettingsNodesScreen> {
  late final TextEditingController _urlController;
  late final TextEditingController _jwtController;
  late final TextEditingController _certDnController;
  late final TextEditingController _p12PathController;
  late final TextEditingController _p12PasswordController;
  late final TextEditingController _windowStartController;
  late final TextEditingController _windowEndController;
  late final TextEditingController _jitterMinController;
  late final TextEditingController _jitterMaxController;

  final TextEditingController _accountIdController = TextEditingController();
  final TextEditingController _aliasController = TextEditingController();
  final TextEditingController _nodeIdController = TextEditingController();
  final TextEditingController _regionController = TextEditingController(
    text: 'US-West',
  );
  final TextEditingController _accentHexController = TextEditingController(
    text: '#6366F1',
  );

  bool _mtlsEnabled = true;
  PlatformType _selectedPlatform = PlatformType.muse;
  TierType _selectedTier = TierType.tier1Rpc;
  LiveEngineType _selectedLiveEngine = LiveEngineType.selkies;
  String? _registrationError;

  @override
  void initState() {
    super.initState();
    final HubConnectionConfig cfg = ref.read(hubControllerProvider).config;
    _urlController = TextEditingController(text: cfg.controlPlaneUrl);
    _jwtController = TextEditingController(text: cfg.jwtToken);
    _certDnController = TextEditingController(text: cfg.clientCertDn);
    _p12PathController = TextEditingController(text: cfg.clientP12Path);
    _p12PasswordController = TextEditingController(text: cfg.clientP12Password);
    _windowStartController = TextEditingController(text: cfg.keepAliveStart);
    _windowEndController = TextEditingController(text: cfg.keepAliveEnd);
    _jitterMinController = TextEditingController(
      text: cfg.jitterMinMinutes.toString(),
    );
    _jitterMaxController = TextEditingController(
      text: cfg.jitterMaxMinutes.toString(),
    );
    _mtlsEnabled = cfg.mtlsEnabled;
  }

  @override
  void dispose() {
    _urlController.dispose();
    _jwtController.dispose();
    _certDnController.dispose();
    _p12PathController.dispose();
    _p12PasswordController.dispose();
    _windowStartController.dispose();
    _windowEndController.dispose();
    _jitterMinController.dispose();
    _jitterMaxController.dispose();
    _accountIdController.dispose();
    _aliasController.dispose();
    _nodeIdController.dispose();
    _regionController.dispose();
    _accentHexController.dispose();
    super.dispose();
  }

  Future<void> _importPairingFromClipboard() async {
    try {
      final ClipboardData? clip = await Clipboard.getData(Clipboard.kTextPlain);
      final String raw = (clip?.text ?? '').trim();
      final HubConnectionConfig imported = await ref
          .read(hubControllerProvider.notifier)
          .importPairingJson(raw);
      if (!mounted) return;
      setState(() {
        _urlController.text = imported.controlPlaneUrl;
        _jwtController.text = imported.jwtToken;
        _mtlsEnabled = imported.mtlsEnabled;
        _certDnController.text = imported.clientCertDn;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已导入配对 JSON 并连接 ${imported.controlPlaneUrl}'),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('导入配对 JSON 失败: $error')),
      );
    }
  }

  Future<void> _copyPairingToClipboard() async {
    final String jsonPayload =
        ref.read(hubControllerProvider.notifier).exportPairingJson();
    await Clipboard.setData(ClipboardData(text: jsonPayload));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制当前配对 JSON 到剪贴板')),
    );
  }

  Future<void> _pickClientP12Certificate() async {
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['p12', 'pfx'],
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) {
        return;
      }
      final PlatformFile selected = picked.files.single;
      String resolvedPath = (selected.path ?? '').trim();
      final Uint8List? bytes = selected.bytes;
      if (bytes != null && bytes.isNotEmpty) {
        try {
          final String dbDir = await getDatabasesPath();
          final String targetPath = p.join(dbDir, 'client_mtls_bundle.p12');
          await File(targetPath).writeAsBytes(bytes, flush: true);
          resolvedPath = targetPath;
        } catch (_) {
          // Fall back to picker path when databases path is unavailable.
        }
      }
      if (!mounted) return;
      if (resolvedPath.isNotEmpty) {
        setState(() {
          _p12PathController.text = resolvedPath;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已导入客户端证书: ${selected.name}')),
        );
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('选择 .p12 证书失败: $error')),
      );
    }
  }

  Future<void> _saveConnectionConfig() async {
    final int minJitter = int.tryParse(_jitterMinController.text.trim()) ?? 30;
    final int maxJitter = int.tryParse(_jitterMaxController.text.trim()) ?? 90;
    final HubConnectionConfig next = HubConnectionConfig(
      controlPlaneUrl: _urlController.text.trim(),
      jwtToken: _jwtController.text.trim(),
      mtlsEnabled: _mtlsEnabled,
      clientCertDn: _certDnController.text.trim(),
      clientP12Path: _p12PathController.text.trim(),
      clientP12Password: _p12PasswordController.text,
      keepAliveStart: _windowStartController.text.trim(),
      keepAliveEnd: _windowEndController.text.trim(),
      jitterMinMinutes: minJitter,
      jitterMaxMinutes: maxJitter >= minJitter ? maxJitter : minJitter + 15,
    );
    await ref.read(hubControllerProvider.notifier).updateConnectionConfig(next);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('控制面配对与合规保活配置已持久化保存')),
    );
  }

  Future<void> _registerAccount() async {
    final String accountId = _accountIdController.text.trim();
    final String alias = _aliasController.text.trim();
    final String nodeId = _nodeIdController.text.trim();
    if (accountId.isEmpty || alias.isEmpty || nodeId.isEmpty) {
      setState(() {
        _registrationError = '请完整填写 account_id、账号别名和专属 node_id';
      });
      return;
    }

    final AccountNodeSummary candidate = AccountNodeSummary(
      accountId: accountId,
      alias: alias,
      platform: _selectedPlatform,
      tier: _selectedTier,
      nodeId: nodeId,
      region: _regionController.text.trim(),
      accentHex: _accentHexController.text.trim(),
      healthState: AccountHealthState.offline,
      online: false,
      liveEngine: _selectedLiveEngine,
    );

    final String? error = await ref
        .read(hubControllerProvider.notifier)
        .registerAccountBinding(candidate);
    if (!mounted) return;
    setState(() {
      _registrationError = error;
    });
    if (error == null) {
      _accountIdController.clear();
      _aliasController.clear();
      _nodeIdController.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已新增 1:1 锁定绑定: $alias ↔ $nodeId')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('控制面配对与节点管理'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 28),
        children: <Widget>[
          _SectionCard(
            title: '1. 北向控制面 HTTPS/WSS + JWT + mTLS 配对',
            subtitle: '仅通过单条 443 TLS 通道直连中心网关，绝不占用手机 VPN 槽位。支持复制控制面部署输出的 JSON 一键配对。',
            child: Column(
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: FilledButton.tonalIcon(
                        key: const ValueKey<String>('import_pairing_json_btn'),
                        onPressed:
                            hub.isBusy ? null : _importPairingFromClipboard,
                        icon: const Icon(Icons.content_paste_go_rounded, size: 18),
                        label: const Text(
                          '一键从剪贴板导入配对 JSON',
                          style: TextStyle(fontSize: 12),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: const ValueKey<String>('export_pairing_json_btn'),
                      onPressed: _copyPairingToClipboard,
                      icon: const Icon(Icons.copy_all_rounded, size: 17),
                      label: const Text(
                        '复制当前配对 JSON',
                        style: TextStyle(fontSize: 12),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _urlController,
                  decoration: const InputDecoration(
                    labelText: 'Control Plane HTTPS URL',
                    hintText: 'https://hub.example.com',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _jwtController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Bearer JWT Token',
                    hintText: 'eyJhbGciOiJIUzI1NiIs...',
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: _mtlsEnabled,
                  onChanged: (bool val) => setState(() => _mtlsEnabled = val),
                  title: const Text('启用客户端 mTLS 双向证书认证'),
                  subtitle: const Text('可在应用内直接加载 Caddy 私有 CA 签发的 .p12 客户端证书'),
                ),
                if (_mtlsEnabled) ...<Widget>[
                  const SizedBox(height: 6),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _p12PathController,
                          decoration: InputDecoration(
                            labelText: '.p12 客户端证书路径',
                            hintText: '点击右侧按钮导入 client.p12',
                            suffixIcon: _p12PathController.text.isNotEmpty
                                ? IconButton(
                                    tooltip: '清除证书路径',
                                    onPressed: () {
                                      setState(() {
                                        _p12PathController.clear();
                                      });
                                    },
                                    icon: const Icon(Icons.clear, size: 18),
                                  )
                                : null,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton.tonalIcon(
                        key: const ValueKey<String>('pick_p12_cert_btn'),
                        onPressed: _pickClientP12Certificate,
                        icon: const Icon(Icons.badge_outlined, size: 18),
                        label: const Text('.p12 客户端证书导入'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _p12PasswordController,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: '.p12 证书密码（无密码可留空）',
                      hintText: '输入导出 .p12 时的保护密码',
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _certDnController,
                    decoration: const InputDecoration(
                      labelText: '可选 X-Client-Cert-DN（仅内网反代联调用）',
                      hintText: 'CN=mobile-owner-01',
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: hub.isBusy ? null : _saveConnectionConfig,
                    icon: const Icon(Icons.link_rounded),
                    label: Text(hub.isBusy ? '正在同步…' : '保存配对并重连控制面'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _SectionCard(
            title: '2. 注册 1:1 专属账号 ↔ VPS 节点',
            subtitle: '控制面强制 UNIQUE(account_id) 与 UNIQUE(node_id)，严禁多号共用或跨机漂移。',
            child: Column(
              children: <Widget>[
                TextField(
                  controller: _accountIdController,
                  decoration: const InputDecoration(
                    labelText: 'Account ID',
                    hintText: 'acc_muse_us_05',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _aliasController,
                  decoration: const InputDecoration(
                    labelText: '账号别名（展示于胶囊栏与防误发输入框）',
                    hintText: 'Muse-US-05',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _nodeIdController,
                  decoration: const InputDecoration(
                    labelText: '专属 VPS Node ID',
                    hintText: 'vps-us-05',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: DropdownButtonFormField<PlatformType>(
                        value: _selectedPlatform,
                        decoration: const InputDecoration(labelText: '平台类型'),
                        items: PlatformType.values.map((PlatformType p) {
                          return DropdownMenuItem<PlatformType>(
                            value: p,
                            child: Text(p.displayLabel),
                          );
                        }).toList(),
                        onChanged: (PlatformType? next) {
                          if (next != null) {
                            setState(() => _selectedPlatform = next);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: DropdownButtonFormField<TierType>(
                        value: _selectedTier,
                        decoration: const InputDecoration(labelText: '运行分层'),
                        items: TierType.values.map((TierType t) {
                          return DropdownMenuItem<TierType>(
                            value: t,
                            child: Text(t.displayLabel),
                          );
                        }).toList(),
                        onChanged: (TierType? next) {
                          if (next != null) {
                            setState(() {
                              _selectedTier = next;
                              if (next == TierType.tier3Android) {
                                _selectedLiveEngine =
                                    LiveEngineType.redroidWsScrcpy;
                              }
                            });
                          }
                        },
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: DropdownButtonFormField<LiveEngineType>(
                        value: _selectedLiveEngine,
                        decoration: const InputDecoration(labelText: '实时画面引擎'),
                        items: LiveEngineType.values.map((LiveEngineType e) {
                          return DropdownMenuItem<LiveEngineType>(
                            value: e,
                            child: Text(e.displayLabel),
                          );
                        }).toList(),
                        onChanged: (LiveEngineType? next) {
                          if (next != null) {
                            setState(() => _selectedLiveEngine = next);
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _regionController,
                        decoration: const InputDecoration(labelText: '地区 (Region)'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _accentHexController,
                  decoration: const InputDecoration(
                    labelText: '账号专属防误发主题色 (Hex)',
                    hintText: '#6366F1',
                  ),
                ),
                if (_registrationError != null) ...<Widget>[
                  const SizedBox(height: 8),
                  Text(
                    _registrationError!,
                    style: const TextStyle(
                      color: Color(0xFFFCA5A5),
                      fontSize: 12.5,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: _registerAccount,
                    icon: const Icon(Icons.add_link_rounded),
                    label: const Text('创建 1:1 绑定 (POST /v1/accounts)'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _SectionCard(
            title: '3. 合规养号保活抖动计划（Jittered Keep-Alive）',
            subtitle:
                '仅在账号属地自然作息窗口内进行低频个人真实会话巡检；遇 401/403/验证立即熔断交由人工接管，零反检测或验证码绕过。',
            child: Column(
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _windowStartController,
                        decoration: const InputDecoration(
                          labelText: '活跃起始时间 (当地TZ)',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _windowEndController,
                        decoration: const InputDecoration(
                          labelText: '活跃结束时间 (当地TZ)',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _jitterMinController,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '最小随机抖动 (分钟)',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _jitterMaxController,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(
                          labelText: '最大随机抖动 (分钟)',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _saveConnectionConfig,
                    icon: const Icon(Icons.schedule_rounded),
                    label: const Text('应用保活作息与抖动参数'),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xFF111C33),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Color(0xFF1E293B)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: const TextStyle(
                color: Color(0xFF94A3B8),
                fontSize: 12,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            child,
          ],
        ),
      ),
    );
  }
}
