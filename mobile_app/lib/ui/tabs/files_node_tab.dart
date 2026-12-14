import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/tus_file_client.dart';
import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

/// Tab 3 — Clean Android File Transfer, Scoped Clipboard, and Account Line Status.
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
          const SnackBar(content: Text('无法读取所选文件，请重新选择')),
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
        SnackBar(content: Text('选择文件失败: $error')),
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
      return Center(
        child: Text(
          '暂无选中的账号',
          style: TextStyle(color: AccountPalette.secondaryText(context)),
        ),
      );
    }

    final Color accent = AccountPalette.accentFor(account);
    final List<FileEntry> files = hub.activeFiles;
    final TusUploadProgress? upload = hub.uploadProgress;
    final String? lastClip = hub.activeClipboardText;

    return ListView(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
      children: <Widget>[
        _NodeStatusCard(
          account: account,
          accent: accent,
          onWake: () {
            HapticFeedback.selectionClick();
            ref.read(hubControllerProvider.notifier).wakeCurrentContainer();
          },
          onSleep: () {
            HapticFeedback.selectionClick();
            ref.read(hubControllerProvider.notifier).sleepCurrentContainer();
          },
        ),
        const SizedBox(height: 12),
        _ScopedClipboardCard(
          account: account,
          accent: accent,
          lastClipboardText: lastClip,
          onPushToNode: () {
            HapticFeedback.selectionClick();
            ref
                .read(hubControllerProvider.notifier)
                .pushClipboardToCurrentNode();
          },
          onPullFromNode: () {
            HapticFeedback.selectionClick();
            ref
                .read(hubControllerProvider.notifier)
                .pullClipboardFromCurrentNode();
          },
        ),
        const SizedBox(height: 12),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: accent.withAlpha(
                          Theme.of(context).brightness == Brightness.dark
                              ? 52
                              : 24,
                        ),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        Icons.folder_copy_rounded,
                        color: accent,
                        size: 18,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            '文件互传',
                            style: TextStyle(
                              color: AccountPalette.primaryText(context),
                              fontWeight: FontWeight.w700,
                              fontSize: 15,
                            ),
                          ),
                          Text(
                            '支持大文件断点续传 · 仅传给 ${account.alias}',
                            style: TextStyle(
                              color: AccountPalette.secondaryText(context),
                              fontSize: 11.5,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '刷新文件列表',
                      onPressed: () {
                        HapticFeedback.selectionClick();
                        ref
                            .read(hubControllerProvider.notifier)
                            .refreshActiveFiles();
                      },
                      icon: Icon(
                        Icons.refresh_rounded,
                        size: 20,
                        color: AccountPalette.secondaryText(context),
                      ),
                    ),
                    FilledButton.icon(
                      key: const ValueKey<String>('tus_upload_btn'),
                      onPressed: () => _pickAndUploadFile(context, ref),
                      icon: const Icon(Icons.upload_file_rounded, size: 17),
                      label: const Text('传文件'),
                      style: FilledButton.styleFrom(
                        backgroundColor: accent,
                        foregroundColor: Colors.white,
                        visualDensity: VisualDensity.compact,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                      ),
                    ),
                  ],
                ),
                if (upload != null) ...<Widget>[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AccountPalette.softPillSurface(context),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Row(
                          children: <Widget>[
                            Expanded(
                              child: Text(
                                '${upload.filename}${upload.stagedOffline ? " (等待节点上线)" : ""}',
                                style: TextStyle(
                                  color: AccountPalette.primaryText(context),
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            Text(
                              '${_formatBytes(upload.bytesUploaded)} / ${_formatBytes(upload.totalBytes)}',
                              style: TextStyle(
                                color: AccountPalette.secondaryText(context),
                                fontSize: 11.5,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        LinearProgressIndicator(
                          value: upload.fraction,
                          color: accent,
                          backgroundColor: AccountPalette.subtleBorder(context),
                          minHeight: 6,
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                if (files.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 22),
                    child: Center(
                      child: Text(
                        '还没有文件记录，点右上角「传文件」发送给当前账号',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: AccountPalette.secondaryText(context),
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  )
                else
                  ...files.map((FileEntry entry) {
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 2),
                      dense: true,
                      leading: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: AccountPalette.softPillSurface(context),
                          borderRadius: BorderRadius.circular(11),
                        ),
                        child: Icon(
                          entry.isDir
                              ? Icons.folder_rounded
                              : Icons.insert_drive_file_outlined,
                          color: accent,
                          size: 18,
                        ),
                      ),
                      title: Text(
                        entry.name,
                        style: TextStyle(
                          color: AccountPalette.primaryText(context),
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        _formatBytes(entry.sizeBytes),
                        style: TextStyle(
                          color: AccountPalette.secondaryText(context),
                          fontSize: 11.5,
                        ),
                      ),
                      trailing: entry.isDir
                          ? null
                          : IconButton(
                              tooltip: '下载到手机',
                              onPressed: () => ref
                                  .read(hubControllerProvider.notifier)
                                  .downloadWorkspaceFile(entry),
                              icon: Icon(
                                Icons.download_rounded,
                                color: accent,
                              ),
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

/// Scoped Clipboard Card enforcing explicit one-account-at-a-time push/pull (NEVER broadcast).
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
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: accent.withAlpha(isDark ? 52 : 24),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.content_paste_go_rounded,
                    color: accent,
                    size: 18,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '剪贴板互传',
                        style: TextStyle(
                          color: AccountPalette.primaryText(context),
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                        ),
                      ),
                      Text(
                        '定向收发 · 绝不跨号共享',
                        style: TextStyle(
                          color: AccountPalette.secondaryText(context),
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: _ClipboardTileButton(
                    key: const ValueKey<String>('clipboard_push_btn'),
                    icon: Icons.upload_rounded,
                    title: '发剪贴板',
                    subtitle: '手机 → ${account.alias}',
                    accent: accent,
                    onTap: onPushToNode,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: _ClipboardTileButton(
                    key: const ValueKey<String>('clipboard_pull_btn'),
                    icon: Icons.download_rounded,
                    title: '收剪贴板',
                    subtitle: '${account.alias} → 手机',
                    accent: const Color(0xFF10B981),
                    onTap: onPullFromNode,
                  ),
                ),
              ],
            ),
            if (lastClipboardText != null &&
                lastClipboardText!.isNotEmpty) ...<Widget>[
              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(11),
                decoration: BoxDecoration(
                  color: AccountPalette.softPillSurface(context),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Text(
                  '最近同步：$lastClipboardText',
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AccountPalette.secondaryText(context),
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

class _ClipboardTileButton extends StatelessWidget {
  const _ClipboardTileButton({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Material(
      color: AccountPalette.softPillSurface(context),
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: Row(
            children: <Widget>[
              Container(
                width: 34,
                height: 34,
                decoration: BoxDecoration(
                  color: accent.withAlpha(isDark ? 55 : 28),
                  borderRadius: BorderRadius.circular(11),
                ),
                child: Icon(icon, color: accent, size: 18),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: TextStyle(
                        color: AccountPalette.primaryText(context),
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: TextStyle(
                        color: AccountPalette.secondaryText(context),
                        fontSize: 11,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Clean Account Line Status & Power Controls (zero raw Linux/container jargon).
class _NodeStatusCard extends StatelessWidget {
  const _NodeStatusCard({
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
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final double ramFraction = account.ramUsageRatio;
    final Color healthColor = AccountPalette.healthColor(account.healthState);
    final String healthLabel = AccountPalette.friendlyHealthLabel(
      account.healthState,
      account.online,
    );
    final String flag = AccountPalette.regionFlag(account.region);
    final String region =
        account.region.isEmpty ? '专属线路' : account.region;
    final String ipTail = AccountPalette.ipTail(account.egressIpMasked);

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Container(
                  width: 36,
                  height: 36,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    AccountPalette.platformShortLetter(account.platform),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        account.alias,
                        style: TextStyle(
                          color: AccountPalette.primaryText(context),
                          fontWeight: FontWeight.w700,
                          fontSize: 15,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        '$flag $region $ipTail · 延迟 ${account.latencyMs}ms · 负载 ${account.cpuPercent.toStringAsFixed(0)}%',
                        style: TextStyle(
                          color: AccountPalette.secondaryText(context),
                          fontSize: 12,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: healthColor.withAlpha(isDark ? 48 : 26),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    healthLabel,
                    style: TextStyle(
                      color: healthColor,
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text(
                  '云端内存使用',
                  style: TextStyle(
                    color: AccountPalette.secondaryText(context),
                    fontSize: 12,
                  ),
                ),
                Text(
                  '${account.ramUsedMb} / ${account.ramTotalMb} MB',
                  style: TextStyle(
                    color: AccountPalette.primaryText(context),
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            LinearProgressIndicator(
              value: ramFraction,
              color: accent,
              backgroundColor: AccountPalette.softPillSurface(context),
              minHeight: 7,
              borderRadius: BorderRadius.circular(4),
            ),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: FilledButton.icon(
                    key: const ValueKey<String>('container_wake_btn'),
                    onPressed: onWake,
                    icon: const Icon(Icons.bolt_rounded, size: 18),
                    label: const Text('唤醒画面'),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF10B981),
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: FilledButton.tonalIcon(
                    key: const ValueKey<String>('container_sleep_btn'),
                    onPressed: onSleep,
                    icon: const Icon(Icons.bedtime_outlined, size: 17),
                    label: const Text('省电休眠'),
                    style: FilledButton.styleFrom(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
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
