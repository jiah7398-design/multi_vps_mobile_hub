import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/mux_ws_client.dart';
import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../tabs/chat_tab.dart';
import '../tabs/files_node_tab.dart';
import '../tabs/live_screen_tab.dart';
import '../theme/account_palette.dart';
import '../widgets/account_capsule_bar.dart';
import 'settings_nodes_screen.dart';

/// Main 3-Tab Isolated Workspace styled natively for Android (ColorOS / Material You):
/// - Compact `54px` header with tappable active-account switcher pill, quick Chat/Live flip,
///   Light/AMOLED Dark toggle, and Settings trigger.
/// - Slim `44px` `AccountCapsuleBar` directly underneath for 1-tap switching.
/// - 1:1 Sticky-Pinning Guardrail Banner when `NODE_OFFLINE_STICKY_PINNED` arrives.
/// - Clean `60px` bottom NavigationBar (`聊天` · `远程屏幕` · `文件互传`).
/// - Automatically emits `stream.pause` on Tab 2 blur, account switch, or app backgrounding.
class HomeHubScreen extends ConsumerStatefulWidget {
  const HomeHubScreen({
    super.key,
    this.onLiveControlEvent,
  });

  final LiveControlCallback? onLiveControlEvent;

  @override
  ConsumerState<HomeHubScreen> createState() => _HomeHubScreenState();
}

class _HomeHubScreenState extends ConsumerState<HomeHubScreen>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      ref
          .read(hubControllerProvider.notifier)
          .pauseLiveStream(reason: 'app_background');
    }
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SettingsNodesScreen(),
      ),
    );
  }

  Color _connectionDotColor(
    AccountNodeSummary? active,
    MuxConnectionState connectionState,
  ) {
    if (active != null) {
      return AccountPalette.healthColor(active.healthState);
    }
    switch (connectionState) {
      case MuxConnectionState.connected:
        return const Color(0xFF22C55E);
      case MuxConnectionState.connecting:
      case MuxConnectionState.reconnecting:
        return const Color(0xFFF59E0B);
      case MuxConnectionState.disconnected:
        return const Color(0xFF94A3B8);
    }
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? active = hub.activeAccount;
    final Color accent = active != null
        ? AccountPalette.accentFor(active)
        : const Color(0xFF6366F1);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color statusDot = _connectionDotColor(active, hub.connectionState);
    final bool needsAttention = active?.requiresHumanTakeover ?? false;

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        titleSpacing: 14,
        title: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const ValueKey<String>('header_account_switcher_pill'),
            onTap: () {
              HapticFeedback.selectionClick();
              showAccountMatrixBottomSheet(
                context,
                ref,
                onOpenSettings: _openSettings,
              );
            },
            borderRadius: BorderRadius.circular(20),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 9,
                    height: 9,
                    decoration: BoxDecoration(
                      color: statusDot,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      active?.alias ?? '选择账号',
                      style: TextStyle(
                        color: AccountPalette.primaryText(context),
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (active != null) ...<Widget>[
                    const SizedBox(width: 6),
                    Text(
                      '${AccountPalette.regionFlag(active.region)} ${active.online ? "${active.latencyMs}ms" : "离线"}',
                      style: TextStyle(
                        color: AccountPalette.secondaryText(context),
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                  const SizedBox(width: 2),
                  Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 19,
                    color: AccountPalette.secondaryText(context),
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: <Widget>[
          IconButton(
            key: const ValueKey<String>('quick_live_flip_btn'),
            tooltip: hub.selectedTabIndex == 1 ? '返回聊天' : '查看远程屏幕',
            onPressed: () {
              HapticFeedback.selectionClick();
              final int targetTab = hub.selectedTabIndex == 1 ? 0 : 1;
              ref.read(hubControllerProvider.notifier).setTabIndex(targetTab);
            },
            icon: Badge(
              isLabelVisible: needsAttention && hub.selectedTabIndex != 1,
              smallSize: 8,
              child: Icon(
                hub.selectedTabIndex == 1
                    ? Icons.chat_bubble_outline_rounded
                    : Icons.tv_rounded,
                size: 21,
              ),
            ),
          ),
          IconButton(
            key: const ValueKey<String>('theme_toggle_btn'),
            tooltip: isDark ? '切换浅色外观' : '切换 AMOLED 深色',
            onPressed: () {
              HapticFeedback.selectionClick();
              ref.read(hubControllerProvider.notifier).toggleThemeMode();
            },
            icon: Icon(
              isDark ? Icons.light_mode_rounded : Icons.dark_mode_outlined,
              size: 21,
            ),
          ),
          IconButton(
            key: const ValueKey<String>('open_settings_btn'),
            tooltip: '设置与节点配对',
            onPressed: _openSettings,
            icon: const Icon(Icons.tune_rounded, size: 21),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        children: <Widget>[
          AccountCapsuleBar(
            accounts: hub.accounts,
            activeAccountId: active?.accountId,
            onSelectAccount: (String accountId) {
              ref.read(hubControllerProvider.notifier).selectAccount(accountId);
            },
            onOpenMatrixSheet: () {
              showAccountMatrixBottomSheet(
                context,
                ref,
                onOpenSettings: _openSettings,
              );
            },
          ),
          if (hub.stickyPinningAlert != null)
            _StickyPinningGuardrailBanner(
              alert: hub.stickyPinningAlert!,
              onDismiss: () => ref
                  .read(hubControllerProvider.notifier)
                  .dismissStickyPinningAlert(),
            ),
          if (hub.noticeMessage != null)
            _TransientNoticeBar(
              message: hub.noticeMessage!,
              accent: accent,
              onDismiss: () =>
                  ref.read(hubControllerProvider.notifier).clearNotice(),
            ),
          Expanded(
            child: IndexedStack(
              index: hub.selectedTabIndex,
              children: <Widget>[
                const ChatTab(),
                LiveScreenTab(onControlEvent: widget.onLiveControlEvent),
                const FilesNodeTab(),
              ],
            ),
          ),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: AccountPalette.subtleBorder(context),
              width: 0.6,
            ),
          ),
        ),
        child: NavigationBar(
          selectedIndex: hub.selectedTabIndex,
          onDestinationSelected: (int index) {
            HapticFeedback.selectionClick();
            ref.read(hubControllerProvider.notifier).setTabIndex(index);
          },
          destinations: <NavigationDestination>[
            const NavigationDestination(
              key: ValueKey<String>('tab_chat'),
              icon: Icon(Icons.chat_bubble_outline_rounded),
              selectedIcon: Icon(Icons.chat_bubble_rounded),
              label: '聊天',
            ),
            NavigationDestination(
              key: const ValueKey<String>('tab_live'),
              icon: Badge(
                isLabelVisible: needsAttention,
                label: const Text('!'),
                child: const Icon(Icons.tv_outlined),
              ),
              selectedIcon: const Icon(Icons.tv_rounded),
              label: '远程屏幕',
            ),
            const NavigationDestination(
              key: ValueKey<String>('tab_files'),
              icon: Icon(Icons.folder_outlined),
              selectedIcon: Icon(Icons.folder_rounded),
              label: '文件互传',
            ),
          ],
        ),
      ),
    );
  }
}

/// Prominent guardrail banner displayed on `NODE_OFFLINE_STICKY_PINNED` errors.
class _StickyPinningGuardrailBanner extends StatelessWidget {
  const _StickyPinningGuardrailBanner({
    required this.alert,
    required this.onDismiss,
  });

  final StickyPinningAlert alert;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color bg =
        isDark ? const Color(0xFF431407) : const Color(0xFFFFF7ED);
    final Color border =
        isDark ? const Color(0xFF9A3412) : const Color(0xFFFDBA74);
    final Color titleColor =
        isDark ? const Color(0xFFFFEDD5) : const Color(0xFF9A3412);
    final Color bodyColor =
        isDark ? const Color(0xFFFED7AA) : const Color(0xFFC2410C);

    return Container(
      key: const ValueKey<String>('sticky_pinning_banner'),
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 4),
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.shield_outlined,
            color: titleColor,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '专属线路暂时离线 · 已开启防串号保护',
                  style: TextStyle(
                    color: titleColor,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '节点 ${alert.nodeId} 不可达，系统不会自动切到其他线路以保护账号安全 (${alert.code})。',
                  style: TextStyle(
                    color: bodyColor,
                    fontSize: 11.5,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: Icon(Icons.close_rounded, color: titleColor, size: 18),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}

class _TransientNoticeBar extends StatelessWidget {
  const _TransientNoticeBar({
    required this.message,
    required this.accent,
    required this.onDismiss,
  });

  final String message;
  final Color accent;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 4, 12, 2),
      padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
      decoration: BoxDecoration(
        color: accent.withAlpha(isDark ? 45 : 22),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: <Widget>[
          Icon(Icons.info_outline_rounded, size: 16, color: accent),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: AccountPalette.primaryText(context),
                fontSize: 12,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: Icon(
              Icons.close_rounded,
              size: 16,
              color: AccountPalette.secondaryText(context),
            ),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}
