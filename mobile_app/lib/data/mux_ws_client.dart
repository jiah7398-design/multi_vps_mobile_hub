import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/protocol.dart';

/// Connection lifecycle state for the single Northbound `WSS /v1/mobile/mux` channel.
enum MuxConnectionState {
  disconnected,
  connecting,
  connected,
  reconnecting,
}

typedef WebSocketChannelFactory = WebSocketChannel Function(Uri uri);

/// Single persistent multiplexed WebSocket client connecting to the Control Plane
/// over `WSS /v1/mobile/mux?token=<jwt>` (zero phone VPN slot conflict).
///
/// Supports:
/// - Exponential reconnect backoff (`1s .. 30s`).
/// - Incremental `subscribe` delta cursors (`since_seq`) on switch & reconnect.
/// - Automatic `stream.pause` on account switch or Tab 2 blur so only one
///   foreground VPS encodes live video at any time.
class MuxWsClient {
  MuxWsClient({
    WebSocketChannelFactory? channelFactory,
    this.initialBackoff = const Duration(seconds: 1),
    this.maxBackoff = const Duration(seconds: 30),
  }) : _channelFactory = channelFactory ?? WebSocketChannel.connect;

  WebSocketChannelFactory _channelFactory;
  final Duration initialBackoff;
  final Duration maxBackoff;

  final StreamController<MuxFrame> _frameController =
      StreamController<MuxFrame>.broadcast();
  final StreamController<MuxConnectionState> _stateController =
      StreamController<MuxConnectionState>.broadcast();

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _socketSub;
  Timer? _reconnectTimer;

  String _baseUrl = '';
  String _jwtToken = '';
  bool _manualDisconnect = true;
  bool _disposed = false;
  int _reconnectAttempt = 0;

  MuxConnectionState _state = MuxConnectionState.disconnected;

  /// Tracks currently subscribed account cursors so reconnect automatically resumes deltas.
  final Map<String, int> _subscribedCursors = <String, int>{};

  /// Tracks the single active live-stream account to enforce lazy stream activation.
  String? _activeStreamAccountId;
  String? _activeStreamNodeId;

  /// Sent frames ring buffer for diagnostics & unit testing.
  final List<MuxFrame> sentFramesHistory = <MuxFrame>[];

  Stream<MuxFrame> get frames => _frameController.stream;

  Stream<MuxConnectionState> get connectionStates => _stateController.stream;

  MuxConnectionState get connectionState => _state;

  bool get isConnected => _state == MuxConnectionState.connected;

  String? get activeStreamAccountId => _activeStreamAccountId;

  /// Updates the underlying WebSocket transport factory (e.g. when activating `.p12` mTLS).
  void updateChannelFactory(WebSocketChannelFactory channelFactory) {
    _channelFactory = channelFactory;
  }

  /// Builds the canonical Northbound `wss://` or `ws://` URI for `/v1/mobile/mux`.
  static Uri buildMuxUri({
    required String controlPlaneBaseUrl,
    required String jwtToken,
  }) {
    final String normalized = controlPlaneBaseUrl.trim().replaceAll(
          RegExp(r'/+$'),
          '',
        );
    final Uri httpUri = Uri.parse(normalized);
    final String wsScheme = httpUri.scheme == 'https' ? 'wss' : 'ws';
    final String basePath = httpUri.path.replaceAll(RegExp(r'/+$'), '');
    return httpUri.replace(
      scheme: wsScheme,
      path: '$basePath/v1/mobile/mux',
      queryParameters: <String, String>{'token': jwtToken},
    );
  }

  /// Opens (or re-opens) the persistent multiplexed WebSocket connection.
  Future<void> connect({
    required String controlPlaneBaseUrl,
    required String jwtToken,
  }) async {
    if (_disposed) {
      return;
    }
    _baseUrl = controlPlaneBaseUrl.trim();
    _jwtToken = jwtToken.trim();
    _manualDisconnect = false;
    _reconnectTimer?.cancel();
    _reconnectAttempt = 0;
    await _openSocket();
  }

  Future<void> _openSocket() async {
    if (_disposed || _manualDisconnect) {
      return;
    }
    if (_baseUrl.isEmpty || _jwtToken.isEmpty) {
      _setState(MuxConnectionState.disconnected);
      return;
    }

    await _closeCurrentSocket();
    _setState(
      _reconnectAttempt == 0
          ? MuxConnectionState.connecting
          : MuxConnectionState.reconnecting,
    );

    try {
      final Uri uri = buildMuxUri(
        controlPlaneBaseUrl: _baseUrl,
        jwtToken: _jwtToken,
      );
      final WebSocketChannel channel = _channelFactory(uri);
      _channel = channel;
      _setState(MuxConnectionState.connected);
      _reconnectAttempt = 0;

      // Re-subscribe any known account cursors after reconnect.
      for (final MapEntry<String, int> entry in _subscribedCursors.entries) {
        sendFrame(
          MuxFrame.create(
            type: MuxFrameType.subscribe,
            accountId: entry.key,
            payload: <String, dynamic>{'since_seq': entry.value},
          ),
        );
      }

      _socketSub = channel.stream.listen(
        _onRawMessage,
        onError: (Object error) {
          debugPrint('MuxWsClient stream error: $error');
          _scheduleReconnect();
        },
        onDone: () {
          if (!_manualDisconnect && !_disposed) {
            _scheduleReconnect();
          }
        },
        cancelOnError: true,
      );
    } catch (error) {
      debugPrint('MuxWsClient connect failed: $error');
      _scheduleReconnect();
    }
  }

  void _onRawMessage(dynamic raw) {
    if (raw == null) {
      return;
    }
    try {
      final String text = raw is String ? raw : raw.toString();
      final MuxFrame frame = MuxFrame.fromJsonString(text);
      if (frame.accountId.isNotEmpty && frame.seq > 0) {
        final int current = _subscribedCursors[frame.accountId] ?? 0;
        if (frame.seq > current) {
          _subscribedCursors[frame.accountId] = frame.seq;
        }
      }
      if (!_frameController.isClosed) {
        _frameController.add(frame);
      }
    } catch (error) {
      debugPrint('MuxWsClient dropped malformed frame: $error');
    }
  }

  void _scheduleReconnect() {
    if (_disposed || _manualDisconnect) {
      return;
    }
    _reconnectTimer?.cancel();
    _setState(MuxConnectionState.reconnecting);
    final int exponent = math.min(_reconnectAttempt, 6);
    final int delayMs = math.min(
      initialBackoff.inMilliseconds * (1 << exponent),
      maxBackoff.inMilliseconds,
    );
    _reconnectAttempt += 1;
    _reconnectTimer = Timer(Duration(milliseconds: delayMs), () {
      _openSocket();
    });
  }

  void _setState(MuxConnectionState next) {
    if (_state == next) {
      return;
    }
    _state = next;
    if (!_stateController.isClosed) {
      _stateController.add(next);
    }
  }

  /// Sends a canonical [MuxFrame] on the open multiplexed socket.
  /// Returns `true` if transmitted over the socket, `false` if offline.
  bool sendFrame(MuxFrame frame) {
    sentFramesHistory.add(frame);
    if (sentFramesHistory.length > 200) {
      sentFramesHistory.removeAt(0);
    }
    final WebSocketChannel? channel = _channel;
    if (channel == null || _state != MuxConnectionState.connected) {
      return false;
    }
    try {
      channel.sink.add(frame.toJsonString());
      return true;
    } catch (error) {
      debugPrint('MuxWsClient send failed: $error');
      _scheduleReconnect();
      return false;
    }
  }

  /// Subscribes to incremental frames for [accountId] starting strictly after [sinceSeq].
  bool subscribeAccount(
    String accountId, {
    int sinceSeq = 0,
    String? nodeId,
  }) {
    _assertAccountScope(accountId);
    _subscribedCursors[accountId] = sinceSeq;
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.subscribe,
        accountId: accountId,
        nodeId: nodeId,
        payload: <String, dynamic>{'since_seq': sinceSeq},
      ),
    );
  }

  /// Sends a user chat prompt strictly to the pinned [accountId] / [nodeId].
  bool sendChat({
    required String accountId,
    required String nodeId,
    required String text,
    List<String> attachments = const <String>[],
  }) {
    _assertAccountScope(accountId);
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.chatSend,
        accountId: accountId,
        nodeId: nodeId,
        payload: <String, dynamic>{
          'text': text,
          'attachments': attachments
              .map(
                (String name) => <String, String>{
                  'name': name,
                  'filename': name,
                },
              )
              .toList(),
        },
      ),
    );
  }

  /// Pushes mobile clipboard text strictly to one pinned account (NEVER broadcast).
  bool pushClipboard({
    required String accountId,
    required String nodeId,
    required String text,
  }) {
    _assertAccountScope(accountId);
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.clipboardPush,
        accountId: accountId,
        nodeId: nodeId,
        payload: <String, dynamic>{'text': text},
      ),
    );
  }

  /// Pulls clipboard text strictly from one pinned account (NEVER broadcast).
  bool pullClipboard({
    required String accountId,
    required String nodeId,
  }) {
    _assertAccountScope(accountId);
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.clipboardPull,
        accountId: accountId,
        nodeId: nodeId,
      ),
    );
  }

  /// Starts live video streaming for one foreground account, automatically pausing
  /// any previously active live stream first (Lazy Stream Activation).
  bool startLiveStream({
    required String accountId,
    required String nodeId,
    int fps = 15,
    String quality = 'balanced',
  }) {
    _assertAccountScope(accountId);
    if (_activeStreamAccountId != null && _activeStreamAccountId != accountId) {
      pauseActiveLiveStream(reason: 'account_switched');
    }
    _activeStreamAccountId = accountId;
    _activeStreamNodeId = nodeId;
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.streamStart,
        accountId: accountId,
        nodeId: nodeId,
        payload: <String, dynamic>{
          'fps': fps,
          'quality': quality,
        },
      ),
    );
  }

  /// Emits `stream.pause` for whichever account currently has an active live stream.
  /// Called automatically on account switch, Tab 2 blur, or app backgrounding.
  bool pauseActiveLiveStream({String reason = 'tab_blur'}) {
    final String? activeAcc = _activeStreamAccountId;
    final String? activeNode = _activeStreamNodeId;
    if (activeAcc == null) {
      return false;
    }
    _activeStreamAccountId = null;
    _activeStreamNodeId = null;
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.streamPause,
        accountId: activeAcc,
        nodeId: activeNode,
        payload: <String, dynamic>{'reason': reason},
      ),
    );
  }

  bool wakeContainer({
    required String accountId,
    required String nodeId,
  }) {
    _assertAccountScope(accountId);
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.containerWake,
        accountId: accountId,
        nodeId: nodeId,
      ),
    );
  }

  bool sleepContainer({
    required String accountId,
    required String nodeId,
  }) {
    _assertAccountScope(accountId);
    if (_activeStreamAccountId == accountId) {
      _activeStreamAccountId = null;
      _activeStreamNodeId = null;
    }
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.containerSleep,
        accountId: accountId,
        nodeId: nodeId,
      ),
    );
  }

  /// Notifies the pinned node that human login/2FA takeover is finished so it
  /// can extract fresh cookies/session state and resume watchdog keep-alive.
  bool sendTakeoverComplete({
    required String accountId,
    required String nodeId,
  }) {
    _assertAccountScope(accountId);
    return sendFrame(
      MuxFrame.create(
        type: MuxFrameType.takeoverComplete,
        accountId: accountId,
        nodeId: nodeId,
      ),
    );
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _reconnectTimer?.cancel();
    pauseActiveLiveStream(reason: 'disconnect');
    await _closeCurrentSocket();
    _setState(MuxConnectionState.disconnected);
  }

  Future<void> _closeCurrentSocket() async {
    await _socketSub?.cancel();
    _socketSub = null;
    final WebSocketChannel? channel = _channel;
    _channel = null;
    if (channel != null) {
      try {
        await channel.sink.close();
      } catch (_) {
        // Ignore already-closed socket errors.
      }
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    await disconnect();
    await _frameController.close();
    await _stateController.close();
  }

  static void _assertAccountScope(String accountId) {
    final String cleaned = accountId.trim();
    if (cleaned.isEmpty || cleaned == '*') {
      throw ArgumentError.value(
        accountId,
        'accountId',
        'Mux frame must target a single concrete account_id (wildcards forbidden)',
      );
    }
  }
}
