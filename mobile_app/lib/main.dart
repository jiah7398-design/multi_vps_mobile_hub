import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'models/protocol.dart';
import 'state/hub_providers.dart';
import 'ui/screens/home_hub_screen.dart';
import 'ui/tabs/live_screen_tab.dart';
import 'ui/theme/account_palette.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const ProviderScope(
      child: MobileHubApp(),
    ),
  );
}

/// Root Flutter application with `app_links` deep-link listener for
/// `hubapp://takeover?account=<id>&token=<tok>` jumping directly to that
/// account's Tab 2 Live Screen.
class MobileHubApp extends ConsumerStatefulWidget {
  const MobileHubApp({
    super.key,
    this.enableDeepLinkListener = true,
    this.onLiveControlEvent,
  });

  final bool enableDeepLinkListener;
  final LiveControlCallback? onLiveControlEvent;

  @override
  ConsumerState<MobileHubApp> createState() => _MobileHubAppState();
}

class _MobileHubAppState extends ConsumerState<MobileHubApp> {
  StreamSubscription<Uri>? _linkSub;

  @override
  void initState() {
    super.initState();
    if (widget.enableDeepLinkListener) {
      unawaited(_initDeepLinks());
    }
  }

  Future<void> _initDeepLinks() async {
    try {
      final AppLinks links = AppLinks();

      final Uri? initialUri = await links.getInitialLink();
      if (initialUri != null && mounted) {
        await ref
            .read(hubControllerProvider.notifier)
            .handleDeepLink(initialUri);
      }

      _linkSub = links.uriLinkStream.listen(
        (Uri uri) {
          if (!mounted) return;
          unawaited(
            ref.read(hubControllerProvider.notifier).handleDeepLink(uri),
          );
        },
        onError: (Object error) {
          debugPrint('Deep-link stream error: $error');
        },
      );
    } catch (error) {
      debugPrint('AppLinks initialization skipped: $error');
    }
  }

  @override
  void dispose() {
    unawaited(_linkSub?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final AccountNodeSummary? active = hub.activeAccount;
    final Color accent = active != null
        ? AccountPalette.accentFor(active)
        : const Color(0xFF6366F1);

    return MaterialApp(
      title: 'Multi-VPS Mobile Hub',
      debugShowCheckedModeBanner: false,
      theme: AccountPalette.buildTheme(accent),
      home: HomeHubScreen(
        onLiveControlEvent: widget.onLiveControlEvent,
      ),
    );
  }
}
