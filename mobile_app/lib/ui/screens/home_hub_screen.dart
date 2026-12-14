import 'package:flutter/material.dart';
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

/// Main 3-Tab Isolated Cabin Workspace:
/// - Top persistent `AccountCapsuleBar` for `<30ms` instant switching.
/// - 1:1 Sticky-Pinning Guardrail Banner when `NODE_OFFLINE_STICKY_PINNED` arrives.
/// - Tab 1 (`对话`), Tab 2 (`实时画面`), Tab 3 (`文件与节点`).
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

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? active = hub.activeAccount;
    final Color accent = active != null
        ? AccountPalette.accentFor(active)
        : const Color(0xFF6366F1);

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 14,
        title: Row(
          children: <Widget>[
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: accent,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            const Flexible(
              child: Text(
                'Multi-VPS Mobile Hub',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        actions: <Widget>[
          _MuxStatusBadge(connectionState: hub.connectionState),
          IconButton(
            key: const ValueKey<String>('open_settings_btn'),
            tooltip: '控制面配对与 1:1 节点绑定',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const SettingsNodesScreen(),
                ),
              );
            },
            icon: const Icon(Icons.settings_rounded),
          ),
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
      bottomNavigationBar: NavigationBar(
        selectedIndex: hub.selectedTabIndex,
        indicatorColor: accent.withAlpha(65),
        backgroundColor: const Color(0xFF0F172A),
        onDestinationSelected: (int index) {
          ref.read(hubControllerProvider.notifier).setTabIndex(index);
        },
        destinations: <NavigationDestination>[
          const NavigationDestination(
            key: ValueKey<String>('tab_chat'),
            icon: Icon(Icons.chat_bubble_outline_rounded),
            selectedIcon: Icon(Icons.chat_bubble_rounded),
            label: '对话',
          ),
          NavigationDestination(
            key: const ValueKey<String>('tab_live'),
            icon: Badge(
              isLabelVisible: active?.requiresHumanTakeover ?? false,
              label: const Text('!'),
              child: const Icon(Icons.screenshot_monitor_outlined),
            ),
            selectedIcon: const Icon(Icons.screenshot_monitor_rounded),
            label: '实时画面',
          ),
          const NavigationDestination(
            key: ValueKey<String>('tab_files'),
            icon: Icon(Icons.folder_outlined),
            selectedIcon: Icon(Icons.folder_rounded),
            label: '文件与节点',
          ),
        ],
      ),
    );
  }
}

class _MuxStatusBadge extends StatelessWidget {
  const _MuxStatusBadge({required this.connectionState});

  final MuxConnectionState connectionState;

  @override
  Widget build(BuildContext context) {
    final Color color;
    final String label;
    switch (connectionState) {
      case MuxConnectionState.connected:
        color = const Color(0xFF22C55E);
        label = 'WSS 在线';
        break;
      case MuxConnectionState.connecting:
      case MuxConnectionState.reconnecting:
        color = const Color(0xFFF59E0B);
        label = '重连中';
        break;
      case MuxConnectionState.disconnected:
        color = const Color(0xFF64748B);
        label = '本地缓存';
        break;
    }

    return Container(
      margin: const EdgeInsets.only(right: 4),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withAlpha(40),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withAlpha(120)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: TextStyle(
              color: color,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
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
    return Container(
      key: const ValueKey<String>('sticky_pinning_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      color: const Color(0xFF7C2D12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Icon(
            Icons.gpp_maybe_rounded,
            color: Color(0xFFFDBA74),
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  '1:1 物理锁定保护已触发 (${alert.code})',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '专属节点 ${alert.nodeId} 当前离线，系统严禁漂移至其他 VPS 节点以防账号风控关联。${alert.message}',
                  style: const TextStyle(
                    color: Color(0xFFFFEDD5),
                    fontSize: 11.5,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: const Icon(Icons.close, color: Color(0xFFFDBA74), size: 18),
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
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      color: accent.withAlpha(42),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              message,
              style: const TextStyle(color: Colors.white, fontSize: 12),
            ),
          ),
          IconButton(
            onPressed: onDismiss,
            icon: const Icon(Icons.close, size: 16, color: Colors.white70),
            visualDensity: VisualDensity.compact,
          ),
        ],
      ),
    );
  }
}
