import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

typedef LiveControlCallback = void Function(Map<String, dynamic> event);

/// Tab 2 — Parsec-style Full-Bleed Remote Screen supporting both isolated web sessions
/// and cloud native Android sessions (`TierType.tier3Android`) with a floating glass
/// control dock and Chinese Android virtual nav bar.
class LiveScreenTab extends ConsumerStatefulWidget {
  const LiveScreenTab({
    super.key,
    this.onControlEvent,
    this.enableEmbeddedWebView = false,
  });

  /// Optional test/telemetry hook invoked whenever a live WS control payload is sent.
  final LiveControlCallback? onControlEvent;

  /// Enables embedded `WebViewWidget` rendering on mobile devices when connected.
  /// Defaults to `false` until the user taps `"打开实时画面"` so widget tests run
  /// cleanly without requiring a native WebView platform implementation.
  final bool enableEmbeddedWebView;

  @override
  ConsumerState<LiveScreenTab> createState() => _LiveScreenTabState();
}

class _LiveScreenTabState extends ConsumerState<LiveScreenTab> {
  WebSocketChannel? _liveChannel;
  StreamSubscription<dynamic>? _liveSub;
  String? _connectedNodeId;

  bool _showWebView = false;
  bool _isWebViewLoading = false;
  String? _webViewBoundNodeId;
  WebViewController? _webViewController;

  String _lastEventLog = '轻点画面可直接触控，或点击下方打开实时画面';
  Offset? _lastTapNormalized;

  @override
  void initState() {
    super.initState();
    _showWebView = widget.enableEmbeddedWebView;
  }

  @override
  void dispose() {
    _disconnectLiveWs();
    super.dispose();
  }

  void _disconnectLiveWs() {
    unawaited(_liveSub?.cancel());
    _liveSub = null;
    final WebSocketChannel? channel = _liveChannel;
    _liveChannel = null;
    _connectedNodeId = null;
    if (channel != null) {
      try {
        unawaited(channel.sink.close());
      } catch (_) {
        // Ignore already-closed channel.
      }
    }
  }

  void _ensureLiveWsConnected(
    AccountNodeSummary account,
    HubState hub,
  ) {
    if (_connectedNodeId == account.nodeId && _liveChannel != null) {
      return;
    }
    _disconnectLiveWs();
    if (hub.config.jwtToken.isEmpty &&
        (hub.liveState.takeoverToken ?? '').isEmpty) {
      return;
    }
    try {
      final Uri wsUri = ref.read(tusFileClientProvider).buildLiveWsUri(
            nodeId: account.nodeId,
            takeoverToken: hub.liveState.takeoverToken,
          );
      final WebSocketChannel channel = WebSocketChannel.connect(wsUri);
      _liveChannel = channel;
      _connectedNodeId = account.nodeId;
      _liveSub = channel.stream.listen(
        (dynamic raw) {
          if (!mounted) return;
          setState(() {
            _lastEventLog = '已同步远端回执';
          });
        },
        onError: (Object error) {
          if (!mounted) return;
          setState(() {
            _lastEventLog = '实时通道连接异常，请稍后重试';
          });
        },
      );
    } catch (error) {
      debugPrint('LiveScreenTab WS connect skipped: $error');
    }
  }

  Uri _buildLiveWebUri(AccountNodeSummary account, HubState hub) {
    final String baseUrl = hub.config.controlPlaneUrl.trim().replaceAll(
          RegExp(r'/+$'),
          '',
        );
    final String token =
        (hub.liveState.takeoverToken != null &&
                hub.liveState.takeoverToken!.trim().isNotEmpty)
            ? hub.liveState.takeoverToken!.trim()
            : hub.config.jwtToken.trim();
    return Uri.parse(
      '$baseUrl/v1/proxy/${Uri.encodeComponent(account.nodeId)}/live/',
    ).replace(
      queryParameters: <String, String>{
        if (token.isNotEmpty) 'token': token,
        'fps': hub.liveState.fps.toString(),
      },
    );
  }

  void _openEmbeddedWebView(
    AccountNodeSummary account,
    HubState hub,
  ) {
    if (!hub.liveState.isStreaming) {
      unawaited(ref.read(hubControllerProvider.notifier).startLiveStream());
    }
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      setState(() {
        _showWebView = false;
        _lastEventLog = '当前为触控板预览模式';
      });
      return;
    }
    try {
      final Uri target = _buildLiveWebUri(account, hub);
      final WebViewController ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFF090D16))
        ..setNavigationDelegate(
          NavigationDelegate(
            onPageStarted: (_) {
              if (!mounted) return;
              setState(() => _isWebViewLoading = true);
            },
            onPageFinished: (_) {
              if (!mounted) return;
              setState(() => _isWebViewLoading = false);
            },
            onWebResourceError: (WebResourceError err) {
              if (!mounted) return;
              setState(() {
                _isWebViewLoading = false;
                _lastEventLog = '画面加载提示: ${err.description}';
              });
            },
          ),
        )
        ..loadRequest(target);
      setState(() {
        _webViewController = ctrl;
        _webViewBoundNodeId = account.nodeId;
        _isWebViewLoading = true;
        _showWebView = true;
      });
    } catch (error) {
      setState(() {
        _showWebView = false;
        _isWebViewLoading = false;
        _lastEventLog = '已切换回触控板模式';
      });
    }
  }

  void _reloadWebViewIfAccountChanged(
    AccountNodeSummary account,
    HubState hub,
  ) {
    if (!_showWebView || _webViewController == null) {
      return;
    }
    if (_webViewBoundNodeId == account.nodeId) {
      return;
    }
    _webViewBoundNodeId = account.nodeId;
    final Uri target = _buildLiveWebUri(account, hub);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _webViewController == null) return;
      setState(() => _isWebViewLoading = true);
      unawaited(_webViewController!.loadRequest(target));
    });
  }

  /// Sends a control frame (`touch` | `key` | `android_nav` | `apk_install`) to
  /// `/v1/proxy/{node_id}/live/ws`.
  void _sendLiveControl(
    AccountNodeSummary account,
    HubState hub,
    Map<String, dynamic> event,
  ) {
    final Map<String, dynamic> enriched = <String, dynamic>{
      ...event,
      'account_id': account.accountId,
      'node_id': account.nodeId,
      'engine': account.liveEngine.wireValue,
      'timestamp_ms': nowUtcMs(),
    };
    _ensureLiveWsConnected(account, hub);
    widget.onControlEvent?.call(enriched);
    final WebSocketChannel? channel = _liveChannel;
    if (channel != null) {
      try {
        channel.sink.add(jsonEncode(enriched));
      } catch (error) {
        debugPrint('Live control send error: $error');
      }
    }
    setState(() {
      _lastEventLog = '操作已发送';
    });
  }

  Future<void> _showSoftKeyboardDialog(
    AccountNodeSummary account,
    HubState hub,
  ) async {
    final TextEditingController textCtrl = TextEditingController();
    final String? entered = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) {
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          title: Text('向 ${account.alias} 输入文字'),
          content: TextField(
            controller: textCtrl,
            autofocus: true,
            decoration: const InputDecoration(
              hintText: '输入要发送到远程画面的文本或验证码…',
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(textCtrl.text),
              child: const Text('发送'),
            ),
          ],
        );
      },
    );
    textCtrl.dispose();
    if (entered != null && entered.isNotEmpty) {
      _sendLiveControl(account, hub, <String, dynamic>{
        'action': 'key',
        'text': entered,
      });
    }
  }

  Future<void> _pushApkToAndroidNode(
    AccountNodeSummary account,
    HubState hub,
  ) async {
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['apk'],
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) {
        return;
      }
      final PlatformFile file = picked.files.single;
      final Uint8List? bytes = file.bytes;
      if (bytes != null) {
        await ref
            .read(hubControllerProvider.notifier)
            .uploadFileBytes(filename: file.name, bytes: bytes);
      }
      if (!mounted) return;
      _sendLiveControl(account, hub, <String, dynamic>{
        'action': 'apk_install',
        'filename': file.name,
      });
    } catch (_) {
      _sendLiveControl(account, hub, <String, dynamic>{
        'action': 'apk_install',
        'filename': 'app-release.apk',
      });
    }
  }

  @override
  Widget build(BuildContext context) {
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

    _reloadWebViewIfAccountChanged(account, hub);

    final Color accent = AccountPalette.accentFor(account);
    final bool isAndroidTier = account.tier == TierType.tier3Android;
    final bool inHumanTakeover = account.requiresHumanTakeover ||
        (hub.liveState.takeoverToken ?? '').isNotEmpty;

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(24),
        child: Container(
          decoration: BoxDecoration(
            color: const Color(0xFF090D16),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(
              color: inHumanTakeover
                  ? const Color(0xFFF43F5E).withAlpha(190)
                  : AccountPalette.subtleBorder(context),
              width: inHumanTakeover ? 1.6 : 0.9,
            ),
          ),
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: _showWebView && _webViewController != null
                    ? Stack(
                        children: <Widget>[
                          WebViewWidget(controller: _webViewController!),
                          if (_isWebViewLoading)
                            LinearProgressIndicator(
                              minHeight: 3,
                              color: accent,
                              backgroundColor: Colors.transparent,
                            ),
                        ],
                      )
                    : _InteractiveLiveCanvas(
                        account: account,
                        accent: accent,
                        liveState: hub.liveState,
                        lastTapNormalized: _lastTapNormalized,
                        lastEventLog: _lastEventLog,
                        topInset: inHumanTakeover ? 72 : 18,
                        bottomInset: isAndroidTier ? 128 : 74,
                        onLoadRemoteWebView: () =>
                            _openEmbeddedWebView(account, hub),
                        onTapPosition: (Offset normalized, Size canvasSize) {
                          HapticFeedback.selectionClick();
                          setState(() {
                            _lastTapNormalized = normalized;
                          });
                          final int virtualW = isAndroidTier ? 720 : 1280;
                          final int virtualH = isAndroidTier ? 1280 : 720;
                          _sendLiveControl(account, hub, <String, dynamic>{
                            'action': 'touch',
                            'event': 'tap',
                            'x': (normalized.dx * virtualW).round(),
                            'y': (normalized.dy * virtualH).round(),
                            'norm_x': double.parse(
                              normalized.dx.toStringAsFixed(4),
                            ),
                            'norm_y': double.parse(
                              normalized.dy.toStringAsFixed(4),
                            ),
                          });
                        },
                        onDragDelta: (Offset delta) {
                          final int startX = isAndroidTier ? 360 : 640;
                          final int startY = isAndroidTier ? 640 : 360;
                          _sendLiveControl(account, hub, <String, dynamic>{
                            'action': 'touch',
                            'event': 'swipe',
                            'x': startX,
                            'y': startY,
                            'end_x': (startX + delta.dx).round(),
                            'end_y': (startY + delta.dy).round(),
                            'dx': delta.dx.round(),
                            'dy': delta.dy.round(),
                          });
                        },
                      ),
              ),
              if (inHumanTakeover)
                Positioned(
                  top: 10,
                  left: 10,
                  right: 10,
                  child: _FloatingHumanTakeoverPill(
                    account: account,
                    onCompleteTakeover: () {
                      HapticFeedback.mediumImpact();
                      ref
                          .read(hubControllerProvider.notifier)
                          .completeHumanTakeover();
                    },
                  ),
                ),
              Positioned(
                left: 10,
                right: 10,
                bottom: 10,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    if (isAndroidTier) ...<Widget>[
                      _AndroidVirtualNavBar(
                        accent: accent,
                        onBack: () {
                          HapticFeedback.selectionClick();
                          _sendLiveControl(account, hub, <String, dynamic>{
                            'action': 'android_nav',
                            'nav': 'BACK',
                            'button': 'BACK',
                            'keycode': 4,
                          });
                        },
                        onHome: () {
                          HapticFeedback.selectionClick();
                          _sendLiveControl(account, hub, <String, dynamic>{
                            'action': 'android_nav',
                            'nav': 'HOME',
                            'button': 'HOME',
                            'keycode': 3,
                          });
                        },
                        onRecents: () {
                          HapticFeedback.selectionClick();
                          _sendLiveControl(account, hub, <String, dynamic>{
                            'action': 'android_nav',
                            'nav': 'RECENTS',
                            'button': 'RECENTS',
                            'keycode': 187,
                          });
                        },
                        onPushApk: () {
                          HapticFeedback.selectionClick();
                          _pushApkToAndroidNode(account, hub);
                        },
                      ),
                      const SizedBox(height: 8),
                    ],
                    _FloatingControlDock(
                      accent: accent,
                      liveState: hub.liveState,
                      showWebView: _showWebView,
                      onToggleStream: () {
                        HapticFeedback.selectionClick();
                        final HubController ctrl =
                            ref.read(hubControllerProvider.notifier);
                        if (hub.liveState.isStreaming) {
                          ctrl.pauseLiveStream(reason: 'user_toggle');
                          _disconnectLiveWs();
                        } else {
                          ctrl.startLiveStream();
                          _ensureLiveWsConnected(account, hub);
                        }
                      },
                      onToggleViewMode: () {
                        HapticFeedback.selectionClick();
                        if (_showWebView) {
                          setState(() => _showWebView = false);
                        } else {
                          _openEmbeddedWebView(account, hub);
                        }
                      },
                      onCycleFps: () {
                        HapticFeedback.selectionClick();
                        final int nextFps = hub.liveState.fps >= 30 ? 15 : 30;
                        ref
                            .read(hubControllerProvider.notifier)
                            .setLiveFps(nextFps);
                      },
                      onOpenKeyboard: () {
                        HapticFeedback.selectionClick();
                        _showSoftKeyboardDialog(account, hub);
                      },
                      onReloadWebView: () {
                        HapticFeedback.selectionClick();
                        _openEmbeddedWebView(account, hub);
                      },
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

/// Sleek floating top pill shown only when human login/2FA confirmation is needed.
class _FloatingHumanTakeoverPill extends StatelessWidget {
  const _FloatingHumanTakeoverPill({
    required this.account,
    required this.onCompleteTakeover,
  });

  final AccountNodeSummary account;
  final VoidCallback onCompleteTakeover;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('human_takeover_banner'),
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      decoration: BoxDecoration(
        color: const Color(0xFF1F1219).withAlpha(235),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFF43F5E).withAlpha(180)),
      ),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.lock_person_rounded,
            color: Color(0xFFFDA4AF),
            size: 18,
          ),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              '请在下方亲自完成一次登录确认',
              style: TextStyle(
                color: Colors.white,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            key: const ValueKey<String>('takeover_complete_btn'),
            onPressed: onCompleteTakeover,
            icon: const Icon(Icons.check_rounded, size: 16),
            label: const Text('登录完成', style: TextStyle(fontSize: 12)),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
              foregroundColor: Colors.white,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Parsec-style compact floating glass dock at the bottom of the viewport.
class _FloatingControlDock extends StatelessWidget {
  const _FloatingControlDock({
    required this.accent,
    required this.liveState,
    required this.showWebView,
    required this.onToggleStream,
    required this.onToggleViewMode,
    required this.onCycleFps,
    required this.onOpenKeyboard,
    required this.onReloadWebView,
  });

  final Color accent;
  final LiveSessionState liveState;
  final bool showWebView;
  final VoidCallback onToggleStream;
  final VoidCallback onToggleViewMode;
  final VoidCallback onCycleFps;
  final VoidCallback onOpenKeyboard;
  final VoidCallback onReloadWebView;

  @override
  Widget build(BuildContext context) {
    final int fps = liveState.fps >= 30 ? 30 : 15;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A).withAlpha(220),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Colors.white.withAlpha(24)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            _DockActionChip(
              key: const ValueKey<String>('live_stream_toggle_btn'),
              icon: liveState.isStreaming
                  ? Icons.pause_rounded
                  : Icons.play_arrow_rounded,
              label: liveState.isStreaming ? '暂停' : '开启',
              highlighted: liveState.isStreaming,
              accent: accent,
              onTap: onToggleStream,
            ),
            const SizedBox(width: 6),
            _DockActionChip(
              key: const ValueKey<String>('live_view_mode_toggle'),
              icon: showWebView
                  ? Icons.touch_app_outlined
                  : Icons.tv_rounded,
              label: showWebView ? '触控板' : '实时画面',
              highlighted: showWebView,
              accent: accent,
              onTap: onToggleViewMode,
            ),
            const SizedBox(width: 6),
            _DockActionChip(
              key: const ValueKey<String>('live_keyboard_btn'),
              icon: Icons.keyboard_alt_outlined,
              label: '输入',
              highlighted: false,
              accent: accent,
              onTap: onOpenKeyboard,
            ),
            const SizedBox(width: 6),
            _DockActionChip(
              key: const ValueKey<String>('fps_saver_toggle'),
              icon: Icons.speed_rounded,
              label: '$fps帧',
              highlighted: fps >= 30,
              accent: accent,
              onTap: onCycleFps,
            ),
            if (showWebView) ...<Widget>[
              const SizedBox(width: 6),
              _DockActionChip(
                icon: Icons.refresh_rounded,
                label: '刷新',
                highlighted: false,
                accent: accent,
                onTap: onReloadWebView,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DockActionChip extends StatelessWidget {
  const _DockActionChip({
    super.key,
    required this.icon,
    required this.label,
    required this.highlighted,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool highlighted;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: highlighted ? accent.withAlpha(65) : Colors.white.withAlpha(16),
      borderRadius: BorderRadius.circular(16),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                icon,
                size: 16,
                color: highlighted ? Colors.white : const Color(0xFFE2E8F0),
              ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  color: highlighted ? Colors.white : const Color(0xFFE2E8F0),
                  fontSize: 12,
                  fontWeight: highlighted ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InteractiveLiveCanvas extends StatelessWidget {
  const _InteractiveLiveCanvas({
    required this.account,
    required this.accent,
    required this.liveState,
    required this.lastTapNormalized,
    required this.lastEventLog,
    required this.topInset,
    required this.bottomInset,
    required this.onLoadRemoteWebView,
    required this.onTapPosition,
    required this.onDragDelta,
  });

  final AccountNodeSummary account;
  final Color accent;
  final LiveSessionState liveState;
  final Offset? lastTapNormalized;
  final String lastEventLog;
  final double topInset;
  final double bottomInset;
  final VoidCallback onLoadRemoteWebView;
  final void Function(Offset normalized, Size size) onTapPosition;
  final ValueChanged<Offset> onDragDelta;

  @override
  Widget build(BuildContext context) {
    final bool isAndroid = account.tier == TierType.tier3Android;
    final String flag = AccountPalette.regionFlag(account.region);
    final String region =
        account.region.isEmpty ? '专属线路' : account.region;

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final Size size = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : 360,
          constraints.maxHeight.isFinite ? constraints.maxHeight : 480,
        );
        return GestureDetector(
          key: const ValueKey<String>('live_touch_canvas'),
          behavior: HitTestBehavior.opaque,
          onTapUp: (TapUpDetails details) {
            final double nx =
                (details.localPosition.dx / size.width).clamp(0.0, 1.0);
            final double ny =
                (details.localPosition.dy / size.height).clamp(0.0, 1.0);
            onTapPosition(Offset(nx, ny), size);
          },
          onPanEnd: (DragEndDetails details) {
            final Offset velocity = details.velocity.pixelsPerSecond;
            if (velocity.distance > 40) {
              onDragDelta(velocity / 20);
            }
          },
          child: Stack(
            children: <Widget>[
              Center(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(20, topInset, 20, bottomInset),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Container(
                        width: 64,
                        height: 64,
                        decoration: BoxDecoration(
                          color: accent.withAlpha(36),
                          borderRadius: BorderRadius.circular(22),
                        ),
                        child: Icon(
                          isAndroid
                              ? Icons.smartphone_rounded
                              : Icons.tv_rounded,
                          size: 32,
                          color: liveState.isStreaming
                              ? accent
                              : const Color(0xFF94A3B8),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        isAndroid
                            ? '${account.alias} · 云端安卓屏幕'
                            : '${account.alias} · 云端独立屏幕',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '$flag $region · 离开页面自动省电暂停',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 12.5,
                        ),
                      ),
                      const SizedBox(height: 16),
                      FilledButton.icon(
                        key: const ValueKey<String>('load_remote_webview_btn'),
                        onPressed: onLoadRemoteWebView,
                        icon: const Icon(Icons.play_arrow_rounded, size: 20),
                        label: const Text('打开实时画面'),
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 11,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(18),
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        liveState.lastActionFeedback.isNotEmpty
                            ? liveState.lastActionFeedback
                            : lastEventLog,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFF64748B),
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (lastTapNormalized != null)
                Positioned(
                  left: (lastTapNormalized!.dx * size.width) - 14,
                  top: (lastTapNormalized!.dy * size.height) - 14,
                  child: IgnorePointer(
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(color: accent, width: 2),
                        color: accent.withAlpha(55),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

/// Floating glass Chinese Android Virtual Navigation Bar (`返回` / `桌面` / `多任务` + `装应用`).
class _AndroidVirtualNavBar extends StatelessWidget {
  const _AndroidVirtualNavBar({
    required this.accent,
    required this.onBack,
    required this.onHome,
    required this.onRecents,
    required this.onPushApk,
  });

  final Color accent;
  final VoidCallback onBack;
  final VoidCallback onHome;
  final VoidCallback onRecents;
  final VoidCallback onPushApk;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('android_virtual_nav_bar'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A).withAlpha(225),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: accent.withAlpha(110)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: <Widget>[
          _NavActionButton(
            key: const ValueKey<String>('android_nav_back'),
            icon: Icons.arrow_back_ios_new_rounded,
            label: '返回',
            onPressed: onBack,
          ),
          _NavActionButton(
            key: const ValueKey<String>('android_nav_home'),
            icon: Icons.circle_outlined,
            label: '桌面',
            onPressed: onHome,
          ),
          _NavActionButton(
            key: const ValueKey<String>('android_nav_recents'),
            icon: Icons.crop_square_rounded,
            label: '多任务',
            onPressed: onRecents,
          ),
          FilledButton.icon(
            key: const ValueKey<String>('android_nav_apk_push'),
            onPressed: onPushApk,
            icon: const Icon(Icons.android_rounded, size: 16),
            label: const Text('装应用', style: TextStyle(fontSize: 12)),
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: Colors.white,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _NavActionButton extends StatelessWidget {
  const _NavActionButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onPressed,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 17, color: Colors.white),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(
                fontSize: 10.5,
                color: Color(0xFFCBD5E1),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
