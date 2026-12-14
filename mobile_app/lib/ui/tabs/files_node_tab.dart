import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tus_file_client.dart';
import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

/// Tab 3 — Bidirectional Files (`tus` 1.0.0 + HTTP Range), Scoped Clipboard,
/// VPS Telemetry (CPU/RAM gauges), and Container Wake/Sleep Controls.
class FilesNodeTab extends ConsumerWidget {
  const FilesNodeTab({super.key});

  Future<void> _pickAndUploadFile(BuildContext context, WidgetRef ref) async {
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        withData: true,
        allowMultiple: false,
      );
      if (picked == null || picked.files.isEmpty) {
        return;
      }
      final PlatformFile file = picked.files.single;
      final Uint8List? bytes = file.bytes;
      if (bytes == null) {
        if (!context.mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法读取文件字节，请重新选择')),
        );
        return;
      }
      await ref.read(hubControllerProvider.notifier).uploadFileBytes(
            filename: file.name,
            bytes: bytes,
          );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('文件选择失败: $error')),
      );
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? account = hub.activeAccount;
    if (account == null) {
      return const Center(child: Text('暂无选中的 VPS 节点'));
    }

    final Color accent = AccountPalette.accentFor(account);
    final List<FileEntry> files = hub.activeFiles;
    final TusUploadProgress? upload = hub.uploadProgress;
    final String? lastClip = hub.activeClipboardText;

    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
      children: <Widget>[
        _NodeTelemetryCard(
          account: account,
          accent: accent,
          onWake: () =>
              ref.read(hubControllerProvider.notifier).wakeCurrentContainer(),
          onSleep: () =>
              ref.read(hubControllerProvider.notifier).sleepCurrentContainer(),
        ),
        const SizedBox(height: 12),
        _ScopedClipboardCard(
          account: account,
          accent: accent,
          lastClipboardText: lastClip,
          onPushToNode: () => ref
              .read(hubControllerProvider.notifier)
              .pushClipboardToCurrentNode(),
          onPullFromNode: () => ref
              .read(hubControllerProvider.notifier)
              .pullClipboardFromCurrentNode(),
        ),
        const SizedBox(height: 12),
        Card(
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
                Row(
                  children: <Widget>[
                    Icon(Icons.folder_copy_outlined, color: accent, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '双向文件工作区 · ${account.nodeId}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新远端工作区文件列表',
                      onPressed: () => ref
                          .read(hubControllerProvider.notifier)
                          .refreshActiveFiles(),
                      icon: const Icon(Icons.refresh_rounded, size: 20),
                    ),
                    FilledButton.icon(
                      key: const ValueKey<String>('tus_upload_btn'),
                      onPressed: () => _pickAndUploadFile(context, ref),
                      icon: const Icon(Icons.upload_file_rounded, size: 17),
                      label: const Text('tus 断点上传'),
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: Colors.white,
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  ],
                ),
                if (upload != null) ...<Widget>[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF0F172A),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: accent.withAlpha(90)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '${upload.filename}${upload.stagedOffline ? " (控制面离线暂存)" : ""}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w500,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Text(
                              '${_formatBytes(upload.bytesUploaded)} / ${_formatBytes(upload.totalBytes)}',
                              style: const TextStyle(
                                color: Color(0xFF94A3B8),
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: upload.fraction,
                          color: accent,
                          backgroundColor: const Color(0xFF1E293B),
                          minHeight: 6,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                if (files.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Center(
                      child: Text(
                        '当前节点 inbox / outbox 暂无缓存文件，点击右上角上传或刷新',
                        style: TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  )
                else
                  ...files.map((FileEntry entry) {
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      leading: Icon(
                        entry.isDir
                            ? Icons.folder_rounded
                            : Icons.insert_drive_file_outlined,
                        color: accent,
                      ),
                      title: Text(
                        entry.name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                        ),
                      ),
                      subtitle: Text(
                        '${entry.area.toUpperCase()} · ${_formatBytes(entry.sizeBytes)}',
                        style: const TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 11.5,
                        ),
                      ),
                      trailing: entry.isDir
                          ? null
                          : IconButton(
                              tooltip: 'HTTP Range 断点下载',
                              onPressed: () => ref
                                  .read(hubControllerProvider.notifier)
                                  .downloadWorkspaceFile(entry),
                              icon: const Icon(Icons.download_rounded),
                            ),
                    );
                  }),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Scoped Clipboard Card enforcing explicit one-node-at-a-time push/pull (NEVER broadcast).
class _ScopedClipboardCard extends StatelessWidget {
  const _ScopedClipboardCard({
    required this.account,
    required this.accent,
    required this.lastClipboardText,
    required this.onPushToNode,
    required this.onPullFromNode,
  });

  final AccountNodeSummary account;
  final Color accent;
  final String? lastClipboardText;
  final VoidCallback onPushToNode;
  final VoidCallback onPullFromNode;

  @override
  Widget build(BuildContext context) {
    return Card(
      color: const Color(0xFF111C33),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: accent.withAlpha(80)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.content_paste_go_rounded, color: accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '作用域剪贴板 · 仅限 [${account.alias}]',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                ),
                const Text(
                  '绝不跨号广播',
                  style: TextStyle(color: Color(0xFF94A3B8), fontSize: 11),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const ValueKey<String>('clipboard_push_btn'),
                    onPressed: onPushToNode,
                    icon: const Icon(Icons.upload_rounded, size: 17),
                    label: const Text(
                      '推送手机剪贴板 → 当前节点',
                      style: TextStyle(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey<String>('clipboard_pull_btn'),
                    onPressed: onPullFromNode,
                    icon: const Icon(Icons.download_rounded, size: 17),
                    label: const Text(
                      '拉取当前节点剪贴板 → 手机',
                      style: TextStyle(fontSize: 12),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
            if (lastClipboardText != null &&
                lastClipboardText!.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F172A),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '最近定向同步内容: $lastClipboardText',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFCBD5E1),
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// VPS CPU/RAM telemetry gauges + Container Wake/Sleep lifecycle buttons.
class _NodeTelemetryCard extends StatelessWidget {
  const _NodeTelemetryCard({
    required this.account,
    required this.accent,
    required this.onWake,
    required this.onSleep,
  });

  final AccountNodeSummary account;
  final Color accent;
  final VoidCallback onWake;
  final VoidCallback onSleep;

  @override
  Widget build(BuildContext context) {
    final double cpuFraction = (account.cpuPercent / 100.0).clamp(0.0, 1.0);
    final double ramFraction = account.ramUsageRatio;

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
            Row(
              children: <Widget>[
                Icon(Icons.dns_rounded, color: accent, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '1:1 专属 VPS · ${account.nodeId} (${account.region})',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                      fontSize: 14,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: AccountPalette.healthColor(account.healthState)
                        .withAlpha(45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    account.healthState.displayLabel,
                    style: TextStyle(
                      color: AccountPalette.healthColor(account.healthState),
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '原生出口 IP: ${account.egressIpMasked.isEmpty ? "未上报" : account.egressIpMasked} · 延迟 ${account.latencyMs}ms · 引擎 ${account.liveEngine.displayLabel}',
              style: const TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
            ),
            const SizedBox(height: 12),
            _GaugeRow(
              label: 'CPU 占用',
              valueLabel: '${account.cpuPercent.toStringAsFixed(1)}%',
              fraction: cpuFraction,
              color: accent,
            ),
            const SizedBox(height: 8),
            _GaugeRow(
              label: '内存占用',
              valueLabel: '${account.ramUsedMb} MB / ${account.ramTotalMb} MB',
              fraction: ramFraction,
              color: const Color(0xFF38BDF8),
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey<String>('container_wake_btn'),
                    onPressed: onWake,
                    icon: const Icon(Icons.power_settings_new_rounded, size: 17),
                    label: const Text('唤醒容器 (Wake)'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF16A34A),
                      foregroundColor: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: OutlinedButton.icon(
                    key: const ValueKey<String>('container_sleep_btn'),
                    onPressed: onSleep,
                    icon: const Icon(Icons.bedtime_outlined, size: 17),
                    label: const Text('休眠容器 (Sleep)'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _GaugeRow extends StatelessWidget {
  const _GaugeRow({
    required this.label,
    required this.valueLabel,
    required this.fraction,
    required this.color,
  });

  final String label;
  final String valueLabel;
  final double fraction;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: <Widget>[
            Text(
              label,
              style: const TextStyle(color: Color(0xFFCBD5E1), fontSize: 12),
            ),
            Text(
              valueLabel,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        LinearProgressIndicator(
          value: fraction,
          color: color,
          backgroundColor: const Color(0xFF1E293B),
          minHeight: 7,
          borderRadius: BorderRadius.circular(4),
        ),
      ],
    );
  }
}
