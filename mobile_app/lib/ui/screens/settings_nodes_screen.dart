import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

/// Clean Native Android Settings & Node Pairing Screen with Progressive Disclosure:
/// 1. One-tap Clipboard JSON Pairing + Server Connection.
/// 2. Simple 1:1 Account Registration.
/// 3. Collapsible Advanced Security (.p12 mTLS) & Keep-Alive Schedule drawer.
class SettingsNodesScreen extends ConsumerStatefulWidget {
  const SettingsNodesScreen({super.key});

  @override
  ConsumerState<SettingsNodesScreen> createState() =>
      _SettingsNodesScreenState();
}

class _SettingsNodesScreenState extends ConsumerState<SettingsNodesScreen> {
  static const List<String> _presetHexColors = <String>[
    '#6366F1',
    '#10B981',
    '#0EA5E9',
    '#F59E0B',
    '#EC4899',
    '#8B5CF6',
  ];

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
      HapticFeedback.selectionClick();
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
          content: Text('已导入配对配置并连接 ${imported.controlPlaneUrl}'),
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
    HapticFeedback.selectionClick();
    final String jsonPayload =
        ref.read(hubControllerProvider.notifier).exportPairingJson();
    await Clipboard.setData(ClipboardData(text: jsonPayload));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制配对 JSON 到手机剪贴板')),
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
        SnackBar(content: Text('选择证书失败: $error')),
      );
    }
  }

  Future<void> _saveConnectionConfig() async {
    HapticFeedback.selectionClick();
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
      const SnackBar(content: Text('配置已保存并重新连接')),
    );
  }

  Future<void> _registerAccount() async {
    HapticFeedback.selectionClick();
    final String accountId = _accountIdController.text.trim();
    final String alias = _aliasController.text.trim();
    final String nodeId = _nodeIdController.text.trim();
    if (accountId.isEmpty || alias.isEmpty || nodeId.isEmpty) {
      setState(() {
        _registrationError = '请填写账号编号、显示名称和专属主机编号';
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
        SnackBar(content: Text('已添加独立账号：$alias')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = AccountPalette.primaryText(context);
    final Color secondaryText = AccountPalette.secondaryText(context);
    final Color accent = Theme.of(context).colorScheme.primary;

    return Scaffold(
      appBar: AppBar(
        title: const Text('设置与配对'),
        actions: <Widget>[
          IconButton(
            tooltip: isDark ? '切换浅色外观' : '切换 AMOLED 深色',
            onPressed: () {
              HapticFeedback.selectionClick();
              ref.read(hubControllerProvider.notifier).toggleThemeMode();
            },
            icon: Icon(
              isDark ? Icons.light_mode_rounded : Icons.dark_mode_outlined,
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(14, 8, 14, 28),
        children: <Widget>[
          _SectionCard(
            title: '快速配对服务器',
            subtitle: '粘贴部署脚本生成的配对信息，一步连接所有已绑定节点。',
            child: Column(
              children: <Widget>[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const ValueKey<String>('import_pairing_json_btn'),
                    onPressed:
                        hub.isBusy ? null : _importPairingFromClipboard,
                    icon: const Icon(Icons.content_paste_go_rounded, size: 19),
                    label: const Text('一键从剪贴板导入配对 JSON'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 13),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _urlController,
                  decoration: const InputDecoration(
                    labelText: '服务器地址',
                    hintText: 'https://hub.example.com',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _jwtController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: '访问令牌 (Token)',
                    hintText: '粘贴自动生成的令牌',
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: FilledButton.tonalIcon(
                        onPressed: hub.isBusy ? null : _saveConnectionConfig,
                        icon: const Icon(Icons.link_rounded, size: 18),
                        label: Text(hub.isBusy ? '正在连接…' : '保存并连接'),
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: const ValueKey<String>('export_pairing_json_btn'),
                      onPressed: _copyPairingToClipboard,
                      icon: const Icon(Icons.copy_rounded, size: 17),
                      label: const Text('导出'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _SectionCard(
            title: '添加独立账号',
            subtitle: '每个账号固定绑定一台专属主机，独立线路互不串号。',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: _aliasController,
                  decoration: const InputDecoration(
                    labelText: '账号显示名称',
                    hintText: '例如：Muse-美国主号',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: TextField(
                        controller: _accountIdController,
                        decoration: const InputDecoration(
                          labelText: '账号编号',
                          hintText: 'acc_muse_05',
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _nodeIdController,
                        decoration: const InputDecoration(
                          labelText: '专属主机编号',
                          hintText: 'vps-us-05',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: DropdownButtonFormField<PlatformType>(
                        value: _selectedPlatform,
                        decoration: const InputDecoration(labelText: '应用类型'),
                        items: PlatformType.values.map((PlatformType item) {
                          return DropdownMenuItem<PlatformType>(
                            value: item,
                            child: Text(
                              AccountPalette.platformShortBadge(item),
                            ),
                          );
                        }).toList(),
                        onChanged: (PlatformType? next) {
                          if (next != null) {
                            setState(() {
                              _selectedPlatform = next;
                              if (next == PlatformType.androidApp) {
                                _selectedTier = TierType.tier3Android;
                                _selectedLiveEngine =
                                    LiveEngineType.redroidWsScrcpy;
                              } else if (next == PlatformType.webApp) {
                                _selectedTier = TierType.tier2Web;
                                _selectedLiveEngine = LiveEngineType.selkies;
                              } else {
                                _selectedTier = TierType.tier1Rpc;
                                _selectedLiveEngine = LiveEngineType.selkies;
                              }
                            });
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _regionController,
                        decoration: const InputDecoration(
                          labelText: '所在地区',
                          hintText: 'US-West / JP / SG',
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  '专属区分主题色',
                  style: TextStyle(
                    color: secondaryText,
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: _presetHexColors.map((String hex) {
                    final Color swatch =
                        AccountPalette.tryParseHex(hex) ?? accent;
                    final bool selected =
                        _accentHexController.text.trim().toUpperCase() ==
                            hex.toUpperCase();
                    return GestureDetector(
                      onTap: () {
                        HapticFeedback.selectionClick();
                        setState(() {
                          _accentHexController.text = hex;
                        });
                      },
                      child: Container(
                        width: 30,
                        height: 30,
                        decoration: BoxDecoration(
                          color: swatch,
                          shape: BoxShape.circle,
                          border: selected
                              ? Border.all(color: primaryText, width: 2.5)
                              : null,
                        ),
                        child: selected
                            ? const Icon(
                                Icons.check_rounded,
                                size: 16,
                                color: Colors.white,
                              )
                            : null,
                      ),
                    );
                  }).toList(),
                ),
                if (_registrationError != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Text(
                    _registrationError!,
                    style: const TextStyle(
                      color: Color(0xFFF43F5E),
                      fontSize: 12.5,
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.tonalIcon(
                    onPressed: _registerAccount,
                    icon: const Icon(Icons.add_rounded, size: 19),
                    label: const Text('添加独立账号'),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Card(
            margin: EdgeInsets.zero,
            clipBehavior: Clip.antiAlias,
            child: Theme(
              data: Theme.of(context).copyWith(
                dividerColor: Colors.transparent,
              ),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 4,
                ),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                title: Text(
                  '高级安全与自动保活时段',
                  style: TextStyle(
                    color: primaryText,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: Text(
                  '客户端证书 (.p12) 与日常活跃时间段设置',
                  style: TextStyle(color: secondaryText, fontSize: 12),
                ),
                children: <Widget>[
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _mtlsEnabled,
                    onChanged: (bool val) => setState(() => _mtlsEnabled = val),
                    title: Text(
                      '双向客户端证书加密',
                      style: TextStyle(color: primaryText, fontSize: 14),
                    ),
                    subtitle: Text(
                      '导入私有 CA 签发的 .p12 证书增强连接安全',
                      style: TextStyle(color: secondaryText, fontSize: 12),
                    ),
                  ),
                  if (_mtlsEnabled) ...<Widget>[
                    const SizedBox(height: 6),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _p12PathController,
                            decoration: InputDecoration(
                              labelText: '.p12 证书路径',
                              hintText: '点击右侧选择证书文件',
                              suffixIcon: _p12PathController.text.isNotEmpty
                                  ? IconButton(
                                      tooltip: '清除路径',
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
                          label: const Text('导入'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _p12PasswordController,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: '.p12 证书密码（无密码留空）',
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _certDnController,
                      decoration: const InputDecoration(
                        labelText: '可选证书标识 (X-Client-Cert-DN)',
                        hintText: 'CN=mobile-owner-01',
                      ),
                    ),
                  ],
                  const SizedBox(height: 14),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _windowStartController,
                          decoration: const InputDecoration(
                            labelText: '保活开始时间',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _windowEndController,
                          decoration: const InputDecoration(
                            labelText: '保活结束时间',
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
                            labelText: '最小间隔 (分钟)',
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _jitterMaxController,
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: '最大间隔 (分钟)',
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
                      icon: const Icon(Icons.schedule_rounded, size: 18),
                      label: const Text('保存高级设置'),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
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
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              title,
              style: TextStyle(
                color: AccountPalette.primaryText(context),
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              subtitle,
              style: TextStyle(
                color: AccountPalette.secondaryText(context),
                fontSize: 12,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            child,
          ],
        ),
      ),
    );
  }
}
