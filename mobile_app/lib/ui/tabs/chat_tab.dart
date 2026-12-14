import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';
import '../widgets/account_capsule_bar.dart';

/// Tab 1 — Editorial AI Chat Stream (ChatGPT / Claude Mobile ergonomics for realme GT6).
///
/// Highlights:
/// - Clean borderless AI responses + rounded accent user bubbles.
/// - Thumb-zone bottom composer pill with 1-tap Account Avatar Switcher & `+` Quick Actions sheet.
/// - Per-account isolated unsent draft (`发消息给 <Alias>…`) that never leaks across accounts.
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

  Future<void> _sendMessage(
    AccountNodeSummary account, {
    String? quickText,
  }) async {
    final TextEditingController ctrl =
        _controllerForAccount(account.accountId, '');
    final String textToSend = quickText ?? ctrl.text;
    final List<String> attachments =
        List<String>.from(_attachmentsForAccount(account.accountId));
    if (textToSend.trim().isEmpty && attachments.isEmpty) {
      return;
    }
    HapticFeedback.lightImpact();
    await ref.read(hubControllerProvider.notifier).sendChatMessage(
          overrideText: textToSend,
          attachments: attachments,
        );
    if (!mounted) return;
    setState(() {
      _attachmentsForAccount(account.accountId).clear();
    });
    if (quickText == null) {
      ctrl.clear();
    }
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

  void _openQuickActionsSheet(AccountNodeSummary account, Color accent) {
    HapticFeedback.selectionClick();
    showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (BuildContext sheetContext) {
        final Color surface = AccountPalette.cardSurface(sheetContext);
        final Color primaryText = AccountPalette.primaryText(sheetContext);
        final Color secondaryText = AccountPalette.secondaryText(sheetContext);
        return Container(
          decoration: BoxDecoration(
            color: surface,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
          ),
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 38,
                    height: 4,
                    decoration: BoxDecoration(
                      color: secondaryText.withAlpha(80),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  '快捷操作 · ${account.alias}',
                  style: TextStyle(
                    color: primaryText,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 14),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 10,
                  crossAxisSpacing: 10,
                  childAspectRatio: 2.35,
                  children: <Widget>[
                    _QuickActionTile(
                      icon: Icons.upload_file_rounded,
                      label: '传文件',
                      subtitle: '发送文件到此账号',
                      accent: accent,
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        _pickAndUploadAttachment(account);
                      },
                    ),
                    _QuickActionTile(
                      icon: Icons.content_paste_go_rounded,
                      label: '发剪贴板',
                      subtitle: '手机文本发给它',
                      accent: const Color(0xFF0EA5E9),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        ref
                            .read(hubControllerProvider.notifier)
                            .pushClipboardToCurrentNode();
                      },
                    ),
                    _QuickActionTile(
                      icon: Icons.content_copy_rounded,
                      label: '收剪贴板',
                      subtitle: '复制回手机使用',
                      accent: const Color(0xFF10B981),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        ref
                            .read(hubControllerProvider.notifier)
                            .pullClipboardFromCurrentNode();
                      },
                    ),
                    _QuickActionTile(
                      icon: Icons.tv_rounded,
                      label: '远程屏幕',
                      subtitle: '查看并直接操作',
                      accent: const Color(0xFFF59E0B),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        ref
                            .read(hubControllerProvider.notifier)
                            .setTabIndex(1);
                      },
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? account = hub.activeAccount;
    if (account == null) {
      return Center(
        child: Text(
          '请先在右上角设置中添加独立账号',
          style: TextStyle(color: AccountPalette.secondaryText(context)),
        ),
      );
    }

    final TextEditingController inputController =
        _controllerForAccount(account.accountId, hub.activeDraft);
    final List<String> pendingAttachments =
        _attachmentsForAccount(account.accountId);
    final Color accent = AccountPalette.accentFor(account);
    final List<ChatMessage> messages = hub.activeMessages;
    final bool isDark = Theme.of(context).brightness == Brightness.dark;

    return Column(
      children: <Widget>[
        Expanded(
          child: messages.isEmpty
              ? _EmptyChatPlaceholder(
                  account: account,
                  accent: accent,
                  onQuickPrompt: (String prompt) =>
                      _sendMessage(account, quickText: prompt),
                  onOpenFiles: () =>
                      ref.read(hubControllerProvider.notifier).setTabIndex(2),
                  onOpenLive: () =>
                      ref.read(hubControllerProvider.notifier).setTabIndex(1),
                )
              : ListView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  itemCount: messages.length,
                  itemBuilder: (BuildContext context, int index) {
                    return _ChatMessageItem(
                      message: messages[index],
                      account: account,
                      accent: accent,
                    );
                  },
                ),
        ),
        if (pendingAttachments.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: pendingAttachments.map((String name) {
                return InputChip(
                  label: Text(name, style: const TextStyle(fontSize: 12)),
                  avatar: Icon(Icons.attach_file_rounded,
                      size: 15, color: accent),
                  onDeleted: () {
                    setState(() {
                      pendingAttachments.remove(name);
                    });
                  },
                );
              }).toList(),
            ),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
            child: Container(
              padding: const EdgeInsets.fromLTRB(6, 5, 6, 5),
              decoration: BoxDecoration(
                color: AccountPalette.cardSurface(context),
                borderRadius: BorderRadius.circular(28),
                border: Border.all(
                  color: AccountPalette.subtleBorder(context),
                  width: 0.9,
                ),
                boxShadow: isDark
                    ? const <BoxShadow>[]
                    : <BoxShadow>[
                        BoxShadow(
                          color: Colors.black.withAlpha(14),
                          blurRadius: 16,
                          offset: const Offset(0, 4),
                        ),
                      ],
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        key: const ValueKey<String>(
                          'thumb_account_switcher_btn',
                        ),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          showAccountMatrixBottomSheet(context, ref);
                        },
                        borderRadius: BorderRadius.circular(20),
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: <Widget>[
                            Container(
                              width: 36,
                              height: 36,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: accent,
                                shape: BoxShape.circle,
                              ),
                              child: Text(
                                AccountPalette.platformShortLetter(
                                  account.platform,
                                ),
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            Positioned(
                              right: -1,
                              bottom: -1,
                              child: Container(
                                width: 11,
                                height: 11,
                                decoration: BoxDecoration(
                                  color: AccountPalette.healthColor(
                                    account.healthState,
                                  ),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: AccountPalette.cardSurface(context),
                                    width: 1.8,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: IconButton(
                      key: const ValueKey<String>('chat_plus_action_btn'),
                      tooltip: '快捷功能（传文件 / 剪贴板 / 远程屏幕）',
                      onPressed: () => _openQuickActionsSheet(account, accent),
                      icon: Icon(
                        Icons.add_rounded,
                        size: 22,
                        color: AccountPalette.secondaryText(context),
                      ),
                      visualDensity: VisualDensity.compact,
                      constraints: const BoxConstraints(
                        minWidth: 34,
                        minHeight: 34,
                      ),
                      padding: EdgeInsets.zero,
                    ),
                  ),
                  const SizedBox(width: 4),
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
                      style: TextStyle(
                        color: AccountPalette.primaryText(context),
                        fontSize: 14.5,
                      ),
                      decoration: InputDecoration(
                        hintText: '发消息给 ${account.alias}…',
                        hintStyle: TextStyle(
                          color: AccountPalette.secondaryText(context),
                          fontSize: 14,
                        ),
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 10,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Material(
                      color: accent,
                      shape: const CircleBorder(),
                      child: InkWell(
                        key: const ValueKey<String>('chat_send_btn'),
                        onTap: () => _sendMessage(account),
                        customBorder: const CircleBorder(),
                        child: const SizedBox(
                          width: 36,
                          height: 36,
                          child: Icon(
                            Icons.arrow_upward_rounded,
                            color: Colors.white,
                            size: 20,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _QuickActionTile extends StatelessWidget {
  const _QuickActionTile({
    required this.icon,
    required this.label,
    required this.subtitle,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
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
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        borderRadius: BorderRadius.circular(18),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: <Widget>[
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: accent.withAlpha(isDark ? 55 : 28),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: accent, size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      label,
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

class _EmptyChatPlaceholder extends StatelessWidget {
  const _EmptyChatPlaceholder({
    required this.account,
    required this.accent,
    required this.onQuickPrompt,
    required this.onOpenFiles,
    required this.onOpenLive,
  });

  final AccountNodeSummary account;
  final Color accent;
  final ValueChanged<String> onQuickPrompt;
  final VoidCallback onOpenFiles;
  final VoidCallback onOpenLive;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final String flag = AccountPalette.regionFlag(account.region);
    final String region =
        account.region.isEmpty ? '专属节点' : account.region;
    final String ipTail = AccountPalette.ipTail(account.egressIpMasked);

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: accent.withAlpha(isDark ? 48 : 26),
                borderRadius: BorderRadius.circular(22),
              ),
              child: Icon(
                AccountPalette.platformIcon(account.platform),
                color: accent,
                size: 32,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              account.alias,
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: AccountPalette.primaryText(context),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '$flag $region $ipTail · 独立线路隔离',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                color: AccountPalette.secondaryText(context),
              ),
            ),
            if (account.requiresHumanTakeover) ...<Widget>[
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: onOpenLive,
                icon: const Icon(Icons.lock_open_rounded, size: 18),
                label: const Text('需要人工登录确认 · 立即打开屏幕'),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFF43F5E),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 22),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: <Widget>[
                _StarterChip(
                  icon: Icons.auto_awesome_outlined,
                  label: '总结今日重点信息',
                  accent: accent,
                  onTap: () => onQuickPrompt('帮我总结一下今天的重点信息'),
                ),
                _StarterChip(
                  icon: Icons.folder_open_rounded,
                  label: '查看文件互传',
                  accent: accent,
                  onTap: onOpenFiles,
                ),
                _StarterChip(
                  icon: Icons.tv_rounded,
                  label: '打开远程屏幕',
                  accent: accent,
                  onTap: onOpenLive,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _StarterChip extends StatelessWidget {
  const _StarterChip({
    required this.icon,
    required this.label,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AccountPalette.cardSurface(context),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: AccountPalette.subtleBorder(context)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(icon, size: 15, color: accent),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: AccountPalette.primaryText(context),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ChatMessageItem extends StatelessWidget {
  const _ChatMessageItem({
    required this.message,
    required this.account,
    required this.accent,
  });

  final ChatMessage message;
  final AccountNodeSummary account;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    if (message.isUser) {
      return _UserMessageBubble(message: message, accent: accent);
    }
    return _AssistantEditorialMessage(
      message: message,
      account: account,
      accent: accent,
    );
  }
}

class _UserMessageBubble extends StatelessWidget {
  const _UserMessageBubble({
    required this.message,
    required this.accent,
  });

  final ChatMessage message;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.of(context).size.width * 0.78,
        ),
        margin: const EdgeInsets.only(bottom: 14),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
        decoration: BoxDecoration(
          color: accent,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(20),
            topRight: Radius.circular(20),
            bottomLeft: Radius.circular(20),
            bottomRight: Radius.circular(6),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (message.content.isNotEmpty)
              SelectableText(
                message.content,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 14.5,
                  height: 1.45,
                ),
              ),
            if (message.attachments.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: message.attachments.map((String filename) {
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.white.withAlpha(42),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        const Icon(
                          Icons.insert_drive_file_outlined,
                          size: 13,
                          color: Colors.white,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          filename,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 11.5,
                          ),
                        ),
                      ],
                    ),
                  );
                }).toList(),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _AssistantEditorialMessage extends StatelessWidget {
  const _AssistantEditorialMessage({
    required this.message,
    required this.account,
    required this.accent,
  });

  final ChatMessage message;
  final AccountNodeSummary account;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color primaryText = AccountPalette.primaryText(context);
    final Color secondaryText = AccountPalette.secondaryText(context);

    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.only(top: 2),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: accent.withAlpha(isDark ? 55 : 28),
              borderRadius: BorderRadius.circular(9),
            ),
            child: Text(
              AccountPalette.platformShortLetter(account.platform),
              style: TextStyle(
                color: accent,
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                if (message.content.isNotEmpty)
                  MarkdownBody(
                    data: message.content,
                    selectable: true,
                    styleSheet:
                        MarkdownStyleSheet.fromTheme(Theme.of(context))
                            .copyWith(
                      p: TextStyle(
                        color: primaryText,
                        fontSize: 15,
                        height: 1.55,
                      ),
                      code: TextStyle(
                        backgroundColor: AccountPalette.softPillSurface(context),
                        color: accent,
                        fontFamily: 'monospace',
                        fontSize: 13,
                      ),
                      codeblockDecoration: BoxDecoration(
                        color: AccountPalette.softPillSurface(context),
                        borderRadius: BorderRadius.circular(14),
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
                        avatar: Icon(
                          Icons.insert_drive_file_outlined,
                          size: 14,
                          color: accent,
                        ),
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
                if (message.isStreaming) ...<Widget>[
                  const SizedBox(height: 6),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      SizedBox(
                        width: 11,
                        height: 11,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: accent,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '正在回复…',
                        style: TextStyle(fontSize: 11.5, color: secondaryText),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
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
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AccountPalette.cardSurface(context),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AccountPalette.subtleBorder(context)),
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
                  style: TextStyle(
                    color: AccountPalette.primaryText(context),
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                decoration: BoxDecoration(
                  color: accent.withAlpha(isDark ? 55 : 26),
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
              borderRadius: BorderRadius.circular(12),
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
                  color: AccountPalette.softPillSurface(context),
                  alignment: Alignment.center,
                  child: Text(
                    '图片预览加载失败，可在文件互传中保存',
                    style: TextStyle(
                      color: AccountPalette.secondaryText(context),
                      fontSize: 12,
                    ),
                  ),
                ),
              ),
            ),
          ],
          if (artifact.caption.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              artifact.caption,
              style: TextStyle(
                color: AccountPalette.secondaryText(context),
                fontSize: 12.5,
              ),
            ),
          ],
          if (artifact.filename.isNotEmpty || artifact.sizeBytes > 0) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              '${artifact.filename}${artifact.sizeBytes > 0 ? " · ${(artifact.sizeBytes / 1024).toStringAsFixed(1)} KB" : ""}',
              style: TextStyle(
                color: AccountPalette.secondaryText(context),
                fontSize: 11,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
