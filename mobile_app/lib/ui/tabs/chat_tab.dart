import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

/// Tab 1 — Streaming AI Chat Cabin (Tier 1 Meta Muse + Google Gemini default).
///
/// Features:
/// - Streaming Markdown bubble rendering (`flutter_markdown`).
/// - Muse `delta.presentation` rich image/file artifact cards.
/// - `tus` resumable attachment picker & uploader.
/// - Per-account isolated unsent draft + anti-mis-send placeholder:
///   `发送至 [<Alias> @ <NodeID>]`.
class ChatTab extends ConsumerStatefulWidget {
  const ChatTab({super.key});

  @override
  ConsumerState<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends ConsumerState<ChatTab> {
  final Map<String, TextEditingController> _controllersByAccount =
      <String, TextEditingController>{};
  final Map<String, List<String>> _pendingAttachmentsByAccount =
      <String, List<String>>{};
  final ScrollController _scrollController = ScrollController();

  TextEditingController _controllerForAccount(
    String accountId,
    String initialDraft,
  ) {
    return _controllersByAccount.putIfAbsent(
      accountId,
      () => TextEditingController(text: initialDraft),
    );
  }

  List<String> _attachmentsForAccount(String accountId) {
    return _pendingAttachmentsByAccount.putIfAbsent(
      accountId,
      () => <String>[],
    );
  }

  @override
  void dispose() {
    for (final TextEditingController ctrl in _controllersByAccount.values) {
      ctrl.dispose();
    }
    _controllersByAccount.clear();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _pickAndUploadAttachment(AccountNodeSummary account) async {
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        withData: true,
        allowMultiple: false,
      );
      if (picked == null || picked.files.isEmpty) {
        return;
      }
      final PlatformFile file = picked.files.single;
      final Uint8List? data = file.bytes;
      if (data == null) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法读取所选文件内容，请重试')),
        );
        return;
      }
      final bool ok = await ref
          .read(hubControllerProvider.notifier)
          .uploadFileBytes(filename: file.name, bytes: data);
      if (!mounted) return;
      if (ok) {
        setState(() {
          final List<String> list = _attachmentsForAccount(account.accountId);
          if (!list.contains(file.name)) {
            list.add(file.name);
          }
        });
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('选择附件失败: $error')),
      );
    }
  }

  Future<void> _sendMessage(AccountNodeSummary account) async {
    final TextEditingController ctrl =
        _controllerForAccount(account.accountId, '');
    final List<String> attachments =
        List<String>.from(_attachmentsForAccount(account.accountId));
    await ref.read(hubControllerProvider.notifier).sendChatMessage(
          overrideText: ctrl.text,
          attachments: attachments,
        );
    if (!mounted) return;
    setState(() {
      _attachmentsForAccount(account.accountId).clear();
    });
    ctrl.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? account = hub.activeAccount;
    if (account == null) {
      return const Center(
        child: Text('请先添加一个 1:1 绑定账号'),
      );
    }

    final TextEditingController inputController =
        _controllerForAccount(account.accountId, hub.activeDraft);
    final List<String> pendingAttachments =
        _attachmentsForAccount(account.accountId);
    final Color accent = AccountPalette.accentFor(account);
    final List<ChatMessage> messages = hub.activeMessages;

    return Column(
      children: <Widget>[
        _ChatAccountHeader(
          account: account,
          accent: accent,
          onOpenLiveScreen: () {
            ref.read(hubControllerProvider.notifier).setTabIndex(1);
          },
        ),
        Expanded(
          child: messages.isEmpty
              ? _EmptyChatPlaceholder(account: account, accent: accent)
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 16),
                  itemCount: messages.length,
                  itemBuilder: (BuildContext context, int index) {
                    return _ChatBubble(
                      message: messages[index],
                      accent: accent,
                    );
                  },
                ),
        ),
        if (pendingAttachments.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            color: const Color(0xFF0F172A),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: pendingAttachments.map((String name) {
                return InputChip(
                  label: Text(name, style: const TextStyle(fontSize: 12)),
                  avatar: const Icon(Icons.attach_file, size: 15),
                  onDeleted: () {
                    setState(() {
                      pendingAttachments.remove(name);
                    });
                  },
                );
              }).toList(),
            ),
          ),
        Container(
          decoration: BoxDecoration(
            color: const Color(0xFF0F172A),
            border: Border(
              top: BorderSide(color: accent.withAlpha(110), width: 1.5),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
          child: SafeArea(
            top: false,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: <Widget>[
                Container(
                  width: 4,
                  height: 44,
                  margin: const EdgeInsets.only(right: 8, bottom: 2),
                  decoration: BoxDecoration(
                    color: accent,
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
                IconButton(
                  tooltip: '通过 tus 上传并附带文件',
                  onPressed: () => _pickAndUploadAttachment(account),
                  icon: const Icon(Icons.attach_file),
                ),
                Expanded(
                  child: TextField(
                    key: ValueKey<String>('chat_input_${account.accountId}'),
                    controller: inputController,
                    minLines: 1,
                    maxLines: 5,
                    onChanged: (String value) {
                      ref
                          .read(hubControllerProvider.notifier)
                          .updateDraft(account.accountId, value);
                    },
                    textInputAction: TextInputAction.send,
                    onSubmitted: (_) => _sendMessage(account),
                    decoration: InputDecoration(
                      hintText: '发送至 [${account.alias} @ ${account.nodeId}]',
                      hintStyle: const TextStyle(
                        color: Color(0xFF94A3B8),
                        fontSize: 13.5,
                      ),
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  key: const ValueKey<String>('chat_send_btn'),
                  onPressed: () => _sendMessage(account),
                  style: FilledButton.styleFrom(
                    backgroundColor: accent,
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                  child: const Icon(Icons.send_rounded, size: 20),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _ChatAccountHeader extends StatelessWidget {
  const _ChatAccountHeader({
    required this.account,
    required this.accent,
    required this.onOpenLiveScreen,
  });

  final AccountNodeSummary account;
  final Color accent;
  final VoidCallback onOpenLiveScreen;

  @override
  Widget build(BuildContext context) {
    final Color healthColor = AccountPalette.healthColor(account.healthState);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF111C33),
        border: Border(
          bottom: BorderSide(color: accent.withAlpha(75)),
        ),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: healthColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${account.alias} · ${account.tier.displayLabel} · ${account.healthState.displayLabel}',
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFFE2E8F0),
                fontWeight: FontWeight.w500,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton.icon(
            onPressed: onOpenLiveScreen,
            icon: const Icon(Icons.tv_rounded, size: 16),
            label: Text(
              account.requiresHumanTakeover ? '立即人工接管' : '实时画面',
              style: const TextStyle(fontSize: 12),
            ),
            style: TextButton.styleFrom(
              foregroundColor: account.requiresHumanTakeover
                  ? const Color(0xFFFCA5A5)
                  : accent,
              visualDensity: VisualDensity.compact,
            ),
          ),
        ],
      ),
    );
  }
}

class _EmptyChatPlaceholder extends StatelessWidget {
  const _EmptyChatPlaceholder({
    required this.account,
    required this.accent,
  });

  final AccountNodeSummary account;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircleAvatar(
              radius: 28,
              backgroundColor: accent.withAlpha(40),
              child: Icon(
                AccountPalette.platformIcon(account.platform),
                color: accent,
                size: 28,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              '1:1 物理隔离对话舱 · ${account.alias}',
              style: const TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '所有消息与附件均仅直达固定节点 ${account.nodeId} (${account.region} ${account.egressIpMasked})，草稿与剪贴板绝不跨号泄露。',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12.5,
                color: Color(0xFF94A3B8),
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({
    required this.message,
    required this.accent,
  });

  final ChatMessage message;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final bool isUser = message.isUser;
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.84,
        ),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: isUser ? accent.withAlpha(55) : const Color(0xFF1E293B),
          borderRadius: BorderRadius.only(
            topLeft: const Radius.circular(16),
            topRight: const Radius.circular(16),
            bottomLeft: Radius.circular(isUser ? 16 : 4),
            bottomRight: Radius.circular(isUser ? 4 : 16),
          ),
          border: Border.all(
            color: isUser ? accent.withAlpha(135) : const Color(0xFF334155),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (message.content.isNotEmpty)
              MarkdownBody(
                data: message.content,
                selectable: true,
                styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
                    .copyWith(
                  p: const TextStyle(
                    color: Color(0xFFF1F5F9),
                    fontSize: 14,
                    height: 1.45,
                  ),
                  code: const TextStyle(
                    backgroundColor: Color(0xFF0F172A),
                    color: Color(0xFF7DD3FC),
                    fontFamily: 'monospace',
                    fontSize: 12.5,
                  ),
                ),
              ),
            if (message.attachments.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: message.attachments.map((String filename) {
                  return Chip(
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.insert_drive_file, size: 14),
                    label: Text(
                      filename,
                      style: const TextStyle(fontSize: 11.5),
                    ),
                  );
                }).toList(),
              ),
            ],
            if (message.presentations.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              ...message.presentations.map(
                (PresentationArtifact item) => _PresentationCard(
                  artifact: item,
                  accent: accent,
                ),
              ),
            ],
            const SizedBox(height: 4),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  'seq #${message.seq}',
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF94A3B8),
                  ),
                ),
                if (message.isStreaming) ...<Widget>[
                  const SizedBox(width: 6),
                  SizedBox(
                    width: 10,
                    height: 10,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.6,
                      color: accent,
                    ),
                  ),
                  const SizedBox(width: 4),
                  const Text(
                    '流式生成中…',
                    style: TextStyle(fontSize: 10, color: Color(0xFF94A3B8)),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Renders Muse `delta.presentation` rich image/file artifact cards inline in Tab 1.
class _PresentationCard extends StatelessWidget {
  const _PresentationCard({
    required this.artifact,
    required this.accent,
  });

  final PresentationArtifact artifact;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: accent.withAlpha(110)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                artifact.isImage
                    ? Icons.image_outlined
                    : Icons.description_outlined,
                color: accent,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  artifact.title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: accent.withAlpha(45),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  artifact.kind.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    color: accent,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (artifact.isImage && artifact.url.startsWith('http')) ...<Widget>[
            const SizedBox(height: 8),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Image.network(
                artifact.url,
                height: 150,
                width: double.infinity,
                fit: BoxFit.cover,
                errorBuilder: (
                  BuildContext context,
                  Object error,
                  StackTrace? stackTrace,
                ) =>
                    Container(
                  height: 76,
                  color: const Color(0xFF1E293B),
                  alignment: Alignment.center,
                  child: const Text(
                    '富媒体产物预览（点击保存或下载）',
                    style: TextStyle(color: Color(0xFF94A3B8), fontSize: 12),
                  ),
                ),
              ),
            ),
          ],
          if (artifact.caption.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              artifact.caption,
              style: const TextStyle(
                color: Color(0xFFCBD5E1),
                fontSize: 12,
              ),
            ),
          ],
          if (artifact.filename.isNotEmpty || artifact.sizeBytes > 0) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              '${artifact.filename}${artifact.sizeBytes > 0 ? " · ${(artifact.sizeBytes / 1024).toStringAsFixed(1)} KB" : ""}',
              style: const TextStyle(
                color: Color(0xFF94A3B8),
                fontSize: 11,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
