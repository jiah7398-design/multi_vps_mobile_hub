import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../theme/account_palette.dart';

typedef LiveControlCallback = void Function(Map<String, dynamic> event);

/// Tab 2 — Unified Live Screen supporting BOTH:
/// - **Tier 2 Universal Web** (`Selkies` / `Neko` / `firefox_novnc`)
/// - **Tier 3 Native Android** (`ReDroid` + `ws-scrcpy` with dedicated Android Virtual Nav Bar + APK push)
///
/// Smoothly switches between `"远程实时画面"` (`WebViewWidget` connected to
/// `/v1/proxy/{node_id}/live/?token=<tok>&fps=<fps>`) and `"触控指令画布"`, while
/// transmitting touch/key/Android-nav/APK-install events over `/v1/proxy/{node_id}/live/ws`.
class LiveScreenTab extends ConsumerStatefulWidget {
  const LiveScreenTab({
    super.key,
    this.onControlEvent,
    this.enableEmbeddedWebView = false,
  });

  /// Optional test/telemetry hook invoked whenever a live WS control payload is sent.
  final LiveControlCallback? onControlEvent;

  /// Enables embedded `WebViewWidget` rendering on mobile devices when connected.
  /// Defaults to `false` until the user taps `"加载远程实时桌面/云安卓画面"` so widget tests
  /// run cleanly without requiring a native WebView platform implementation.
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

  String _lastEventLog = '轻触画布发送坐标指令，或点击下方按钮加载实时远程画面';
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
            _lastEventLog = '收到节点回执: $raw';
          });
        },
        onError: (Object error) {
          if (!mounted) return;
          setState(() {
            _lastEventLog = '实时通道异常: $error';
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
        _lastEventLog = '当前平台非 Android/iOS，已保持触控指令画布模式';
      });
      return;
    }
    try {
      final Uri target = _buildLiveWebUri(account, hub);
      final WebViewController ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(const Color(0xFF020617))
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
                _lastEventLog = '远程画面加载提示: ${err.description}';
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
        _lastEventLog = 'WebView 不可用，已自动回退至触控指令画布 ($error)';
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
      _lastEventLog = '已发送指令: ${jsonEncode(event)}';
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
          title: Text('向 ${account.alias} 发送键盘输入'),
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
      return const Center(child: Text('暂无选中的远程节点'));
    }

    _reloadWebViewIfAccountChanged(account, hub);

    final Color accent = AccountPalette.accentFor(account);
    final bool isAndroidTier = account.tier == TierType.tier3Android;
    final bool inHumanTakeover = account.requiresHumanTakeover ||
        (hub.liveState.takeoverToken ?? '').isNotEmpty;

    return Column(
      children: <Widget>[
        if (inHumanTakeover)
          _HumanTakeoverBanner(
            account: account,
            hasTakeoverToken: (hub.liveState.takeoverToken ?? '').isNotEmpty,
            onCompleteTakeover: () {
              ref.read(hubControllerProvider.notifier).completeHumanTakeover();
            },
          ),
        _LiveControlToolbar(
          account: account,
          accent: accent,
          liveState: hub.liveState,
          showWebView: _showWebView,
          onToggleStream: () {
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
          onSelectFps: (int fps) {
            ref.read(hubControllerProvider.notifier).setLiveFps(fps);
          },
          onOpenKeyboard: () => _showSoftKeyboardDialog(account, hub),
          onSelectViewMode: (bool wantWebView) {
            if (wantWebView) {
              _openEmbeddedWebView(account, hub);
            } else {
              setState(() => _showWebView = false);
            }
          },
          onReloadWebView: () => _openEmbeddedWebView(account, hub),
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Container(
                decoration: BoxDecoration(
                  color: const Color(0xFF020617),
                  border: Border.all(
                    color: inHumanTakeover
                        ? const Color(0xFFEF4444)
                        : accent.withAlpha(120),
                    width: 1.5,
                  ),
                  borderRadius: BorderRadius.circular(16),
                ),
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
                        onLoadRemoteWebView: () =>
                            _openEmbeddedWebView(account, hub),
                        onTapPosition: (Offset normalized, Size canvasSize) {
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
            ),
          ),
        ),
        if (isAndroidTier)
          _AndroidVirtualNavBar(
            accent: accent,
            onBack: () => _sendLiveControl(account, hub, <String, dynamic>{
              'action': 'android_nav',
              'nav': 'BACK',
              'button': 'BACK',
              'keycode': 4,
            }),
            onHome: () => _sendLiveControl(account, hub, <String, dynamic>{
              'action': 'android_nav',
              'nav': 'HOME',
              'button': 'HOME',
              'keycode': 3,
            }),
            onRecents: () => _sendLiveControl(account, hub, <String, dynamic>{
              'action': 'android_nav',
              'nav': 'RECENTS',
              'button': 'RECENTS',
              'keycode': 187,
            }),
            onPushApk: () => _pushApkToAndroidNode(account, hub),
          ),
      ],
    );
  }
}

/// Explicit Human Takeover Mode Banner + One-Tap Credential Refresh Button.
class _HumanTakeoverBanner extends StatelessWidget {
  const _HumanTakeoverBanner({
    required this.account,
    required this.hasTakeoverToken,
    required this.onCompleteTakeover,
  });

  final AccountNodeSummary account;
  final bool hasTakeoverToken;
  final VoidCallback onCompleteTakeover;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const ValueKey<String>('human_takeover_banner'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: const BoxDecoration(
        color: Color(0xFF450A0A),
        border: Border(
          bottom: BorderSide(color: Color(0xFFEF4444), width: 1.2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Icon(
                Icons.security_rounded,
                color: Color(0xFFFCA5A5),
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '人工接管模式 · ${account.alias} (${account.healthState.wireValue})',
                  style: const TextStyle(
                    color: Color(0xFFFEE2E2),
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ),
              if (hasTakeoverToken)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF991B1B),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '300s 令牌已就绪',
                    style: TextStyle(fontSize: 10, color: Colors.white),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            '自动保活已熔断暂停（零绕过合规边界）。请在下方原生画面中亲自完成登录或 2FA 验证，完成后点击下方按钮刷新凭证。',
            style: TextStyle(color: Color(0xFFFECACA), fontSize: 11.5),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const ValueKey<String>('takeover_complete_btn'),
              onPressed: onCompleteTakeover,
              icon: const Icon(Icons.verified_user_rounded, size: 18),
              label: const Text('已完成登录/验证，刷新凭证恢复保活'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF16A34A),
                foregroundColor: Colors.white,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LiveControlToolbar extends StatelessWidget {
  const _LiveControlToolbar({
    required this.account,
    required this.accent,
    required this.liveState,
    required this.showWebView,
    required this.onToggleStream,
    required this.onSelectFps,
    required this.onOpenKeyboard,
    required this.onSelectViewMode,
    required this.onReloadWebView,
  });

  final AccountNodeSummary account;
  final Color accent;
  final LiveSessionState liveState;
  final bool showWebView;
  final VoidCallback onToggleStream;
  final ValueChanged<int> onSelectFps;
  final VoidCallback onOpenKeyboard;
  final ValueChanged<bool> onSelectViewMode;
  final VoidCallback onReloadWebView;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      color: const Color(0xFF111C33),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: <Widget>[
            SegmentedButton<bool>(
              key: const ValueKey<String>('live_view_mode_toggle'),
              segments: const <ButtonSegment<bool>>[
                ButtonSegment<bool>(
                  value: false,
                  icon: Icon(Icons.touch_app_outlined, size: 16),
                  label: Text('触控指令画布'),
                ),
                ButtonSegment<bool>(
                  value: true,
                  icon: Icon(Icons.connected_tv_rounded, size: 16),
                  label: Text('远程实时画面'),
                ),
              ],
              selected: <bool>{showWebView},
              onSelectionChanged: (Set<bool> selection) {
                if (selection.isNotEmpty) {
                  onSelectViewMode(selection.first);
                }
              },
              style: const ButtonStyle(
                visualDensity: VisualDensity.compact,
              ),
            ),
            const SizedBox(width: 8),
            FilledButton.tonalIcon(
              key: const ValueKey<String>('live_stream_toggle_btn'),
              onPressed: onToggleStream,
              icon: Icon(
                liveState.isStreaming
                    ? Icons.pause_circle_outline
                    : Icons.play_circle_outline,
                size: 18,
              ),
              label: Text(liveState.isStreaming ? '暂停推流' : '启动画面'),
            ),
            const SizedBox(width: 8),
            SegmentedButton<int>(
              key: const ValueKey<String>('fps_saver_toggle'),
              segments: const <ButtonSegment<int>>[
                ButtonSegment<int>(value: 15, label: Text('15fps 省流')),
                ButtonSegment<int>(value: 30, label: Text('30fps 流畅')),
              ],
              selected: <int>{liveState.fps >= 30 ? 30 : 15},
              onSelectionChanged: (Set<int> selection) {
                if (selection.isNotEmpty) {
                  onSelectFps(selection.first);
                }
              },
              style: const ButtonStyle(
                visualDensity: VisualDensity.compact,
              ),
            ),
            const SizedBox(width: 8),
            IconButton.outlined(
              tooltip: '唤起软键盘发送文字',
              onPressed: onOpenKeyboard,
              icon: const Icon(Icons.keyboard_alt_outlined, size: 19),
            ),
            if (showWebView) ...<Widget>[
              const SizedBox(width: 4),
              IconButton.outlined(
                tooltip: '刷新远程实时画面',
                onPressed: onReloadWebView,
                icon: Icon(Icons.refresh_rounded, size: 19, color: accent),
              ),
            ],
          ],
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
    required this.onLoadRemoteWebView,
    required this.onTapPosition,
    required this.onDragDelta,
  });

  final AccountNodeSummary account;
  final Color accent;
  final LiveSessionState liveState;
  final Offset? lastTapNormalized;
  final String lastEventLog;
  final VoidCallback onLoadRemoteWebView;
  final void Function(Offset normalized, Size size) onTapPosition;
  final ValueChanged<Offset> onDragDelta;

  @override
  Widget build(BuildContext context) {
    final bool isAndroid = account.tier == TierType.tier3Android;
    final String resolution =
        liveState.info?.resolution ?? (isAndroid ? '720x1280' : '1280x720');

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
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Icon(
                        isAndroid
                            ? Icons.phone_android_rounded
                            : Icons.desktop_windows_rounded,
                        size: 48,
                        color: liveState.isStreaming
                            ? accent
                            : const Color(0xFF475569),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        '${account.liveEngine.displayLabel} · $resolution @ ${liveState.fps}fps',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        isAndroid
                            ? 'Tier 3 云端原生 Android (ReDroid + ws-scrcpy) · 127.0.0.1:5555'
                            : 'Tier 2 物理隔离浏览器 (${account.nodeId}) · 切走自动 30s 休眠编码',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        key: const ValueKey<String>('load_remote_webview_btn'),
                        onPressed: onLoadRemoteWebView,
                        icon: const Icon(
                          Icons.play_lesson_rounded,
                          size: 18,
                        ),
                        label: const Text('加载远程实时桌面/云安卓画面'),
                        style: FilledButton.styleFrom(
                          backgroundColor: accent,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0F172A),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF334155)),
                        ),
                        child: Text(
                          liveState.lastActionFeedback.isNotEmpty
                              ? liveState.lastActionFeedback
                              : lastEventLog,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Color(0xFFCBD5E1),
                            fontSize: 11.5,
                          ),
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

/// Dedicated Tier 3 Android Virtual Navigation Bar (`Back` / `Home` / `Recents` + `APK 推送`).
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
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF0F172A),
        border: Border(
          top: BorderSide(color: accent.withAlpha(110), width: 1.4),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: <Widget>[
          _NavActionButton(
            key: const ValueKey<String>('android_nav_back'),
            icon: Icons.arrow_back_ios_new_rounded,
            label: 'Back',
            onPressed: onBack,
          ),
          _NavActionButton(
            key: const ValueKey<String>('android_nav_home'),
            icon: Icons.radio_button_unchecked_rounded,
            label: 'Home',
            onPressed: onHome,
          ),
          _NavActionButton(
            key: const ValueKey<String>('android_nav_recents'),
            icon: Icons.crop_square_rounded,
            label: 'Recents',
            onPressed: onRecents,
          ),
          FilledButton.icon(
            key: const ValueKey<String>('android_nav_apk_push'),
            onPressed: onPushApk,
            icon: const Icon(Icons.android_rounded, size: 17),
            label: const Text('APK 推送', style: TextStyle(fontSize: 12)),
            style: FilledButton.styleFrom(
              backgroundColor: accent,
              foregroundColor: Colors.black,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 18, color: const Color(0xFFE2E8F0)),
            const SizedBox(height: 2),
            Text(
              label,
              style: const TextStyle(
                fontSize: 10.5,
                color: Color(0xFF94A3B8),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
