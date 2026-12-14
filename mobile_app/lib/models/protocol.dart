import 'dart:convert';

import 'package:uuid/uuid.dart';

/// Error codes defined in the frozen wire-protocol contract (`backend/shared/protocol.py`).
const String kErrorNodeOfflineStickyPinned = 'NODE_OFFLINE_STICKY_PINNED';
const String kErrorInvalidAccountScope = 'INVALID_ACCOUNT_SCOPE';

const Uuid _uuid = Uuid();

int nowUtcMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

/// Supported AI / Web / Native Android platform categories.
enum PlatformType {
  muse('muse', 'Muse'),
  gemini('gemini', 'Gemini'),
  webApp('web_app', 'Web App'),
  androidApp('android_app', 'Android');

  const PlatformType(this.wireValue, this.displayLabel);

  final String wireValue;
  final String displayLabel;

  String toJson() => wireValue;

  static PlatformType fromJson(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    for (final PlatformType item in PlatformType.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return PlatformType.webApp;
  }
}

/// Three-tier execution architecture for each 1:1 pinned VPS node.
enum TierType {
  tier1Rpc('tier1_rpc', 'Tier 1 RPC'),
  tier2Web('tier2_web', 'Tier 2 Web'),
  tier3Android('tier3_android', 'Tier 3 Android');

  const TierType(this.wireValue, this.displayLabel);

  final String wireValue;
  final String displayLabel;

  String toJson() => wireValue;

  static TierType fromJson(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    for (final TierType item in TierType.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return TierType.tier2Web;
  }
}

/// 6-state compliance watchdog lifecycle + OFFLINE state.
enum AccountHealthState {
  active('ACTIVE', '在线正常'),
  checking('CHECKING', '巡检中'),
  challengeDetected('CHALLENGE_DETECTED', '检测到验证'),
  pausedAwaitingHuman('PAUSED_AWAITING_HUMAN', '待人工接管'),
  humanTakeover('HUMAN_TAKEOVER', '人工接管中'),
  verifying('VERIFYING', '凭证校验中'),
  offline('OFFLINE', '节点离线');

  const AccountHealthState(this.wireValue, this.displayLabel);

  final String wireValue;
  final String displayLabel;

  String toJson() => wireValue;

  bool get requiresHumanTakeover =>
      this == AccountHealthState.challengeDetected ||
      this == AccountHealthState.pausedAwaitingHuman ||
      this == AccountHealthState.humanTakeover;

  static AccountHealthState fromJson(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    for (final AccountHealthState item in AccountHealthState.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return AccountHealthState.offline;
  }
}

/// Remote live screen streaming backend running inside the pinned VPS node.
enum LiveEngineType {
  selkies('selkies', 'Selkies WebRTC'),
  neko('neko', 'Neko v3'),
  firefoxNovnc('firefox_novnc', 'Firefox noVNC'),
  redroidWsScrcpy('redroid_ws_scrcpy', 'ReDroid ws-scrcpy'),
  none('none', '无远程画面');

  const LiveEngineType(this.wireValue, this.displayLabel);

  final String wireValue;
  final String displayLabel;

  String toJson() => wireValue;

  static LiveEngineType fromJson(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    for (final LiveEngineType item in LiveEngineType.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return LiveEngineType.none;
  }
}

/// Multiplexed WebSocket frame types exchanged over `WSS /v1/mobile/mux`.
enum MuxFrameType {
  // Client -> Node
  subscribe('subscribe'),
  chatSend('chat.send'),
  clipboardPush('clipboard.push'),
  clipboardPull('clipboard.pull'),
  containerWake('container.wake'),
  containerSleep('container.sleep'),
  streamStart('stream.start'),
  streamPause('stream.pause'),
  takeoverComplete('takeover.complete'),

  // Node -> Client
  snapshot('snapshot'),
  chatDelta('chat.delta'),
  chatDone('chat.done'),
  chatPresentation('chat.presentation'),
  clipboardData('clipboard.data'),
  healthUpdate('health.update'),
  fileEvent('file.event'),
  streamReady('stream.ready'),
  error('error');

  const MuxFrameType(this.wireValue);

  final String wireValue;

  String toJson() => wireValue;

  static MuxFrameType? tryFromJson(Object? raw) {
    final String value = (raw ?? '').toString().trim();
    for (final MuxFrameType item in MuxFrameType.values) {
      if (item.wireValue == value) {
        return item;
      }
    }
    return null;
  }

  static MuxFrameType fromJson(Object? raw) {
    final MuxFrameType? parsed = tryFromJson(raw);
    if (parsed == null) {
      throw FormatException('Unknown MuxFrameType: $raw');
    }
    return parsed;
  }
}

/// 1:1 pinned Account <-> VPS Node summary matching `AccountNodeSummary` in Python.
class AccountNodeSummary {
  const AccountNodeSummary({
    required this.accountId,
    required this.alias,
    required this.platform,
    required this.tier,
    required this.nodeId,
    this.region = '',
    this.egressIpMasked = '',
    this.accentHex = '#3B82F6',
    this.healthState = AccountHealthState.offline,
    this.latencyMs = 0,
    this.online = false,
    this.lastSeq = 0,
    this.cpuPercent = 0.0,
    this.ramUsedMb = 0,
    this.ramTotalMb = 0,
    this.liveEngine = LiveEngineType.none,
  });

  final String accountId;
  final String alias;
  final PlatformType platform;
  final TierType tier;
  final String nodeId;
  final String region;
  final String egressIpMasked;
  final String accentHex;
  final AccountHealthState healthState;
  final int latencyMs;
  final bool online;
  final int lastSeq;
  final double cpuPercent;
  final int ramUsedMb;
  final int ramTotalMb;
  final LiveEngineType liveEngine;

  /// Tier 1 defaults to Tab 1 (Chat); Tier 2 Web and Tier 3 Android default to Tab 2 (Live Screen).
  int get defaultTabIndex => tier == TierType.tier1Rpc ? 0 : 1;

  bool get isAndroidTier => tier == TierType.tier3Android;

  bool get requiresHumanTakeover => healthState.requiresHumanTakeover;

  double get ramUsageRatio {
    if (ramTotalMb <= 0) {
      return 0.0;
    }
    final double ratio = ramUsedMb / ramTotalMb;
    if (ratio < 0.0) return 0.0;
    if (ratio > 1.0) return 1.0;
    return ratio;
  }

  AccountNodeSummary copyWith({
    String? accountId,
    String? alias,
    PlatformType? platform,
    TierType? tier,
    String? nodeId,
    String? region,
    String? egressIpMasked,
    String? accentHex,
    AccountHealthState? healthState,
    int? latencyMs,
    bool? online,
    int? lastSeq,
    double? cpuPercent,
    int? ramUsedMb,
    int? ramTotalMb,
    LiveEngineType? liveEngine,
  }) {
    return AccountNodeSummary(
      accountId: accountId ?? this.accountId,
      alias: alias ?? this.alias,
      platform: platform ?? this.platform,
      tier: tier ?? this.tier,
      nodeId: nodeId ?? this.nodeId,
      region: region ?? this.region,
      egressIpMasked: egressIpMasked ?? this.egressIpMasked,
      accentHex: accentHex ?? this.accentHex,
      healthState: healthState ?? this.healthState,
      latencyMs: latencyMs ?? this.latencyMs,
      online: online ?? this.online,
      lastSeq: lastSeq ?? this.lastSeq,
      cpuPercent: cpuPercent ?? this.cpuPercent,
      ramUsedMb: ramUsedMb ?? this.ramUsedMb,
      ramTotalMb: ramTotalMb ?? this.ramTotalMb,
      liveEngine: liveEngine ?? this.liveEngine,
    );
  }

  factory AccountNodeSummary.fromJson(Map<String, dynamic> json) {
    return AccountNodeSummary(
      accountId: (json['account_id'] ?? '').toString(),
      alias: (json['alias'] ?? '').toString(),
      platform: PlatformType.fromJson(json['platform']),
      tier: TierType.fromJson(json['tier']),
      nodeId: (json['node_id'] ?? '').toString(),
      region: (json['region'] ?? '').toString(),
      egressIpMasked: (json['egress_ip_masked'] ?? '').toString(),
      accentHex: (json['accent_hex'] ?? '#3B82F6').toString(),
      healthState: AccountHealthState.fromJson(json['health_state']),
      latencyMs: _asInt(json['latency_ms']),
      online: _asBool(json['online']),
      lastSeq: _asInt(json['last_seq']),
      cpuPercent: _asDouble(json['cpu_percent']),
      ramUsedMb: _asInt(json['ram_used_mb']),
      ramTotalMb: _asInt(json['ram_total_mb']),
      liveEngine: LiveEngineType.fromJson(json['live_engine']),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'account_id': accountId,
      'alias': alias,
      'platform': platform.toJson(),
      'tier': tier.toJson(),
      'node_id': nodeId,
      'region': region,
      'egress_ip_masked': egressIpMasked,
      'accent_hex': accentHex,
      'health_state': healthState.toJson(),
      'latency_ms': latencyMs,
      'online': online,
      'last_seq': lastSeq,
      'cpu_percent': cpuPercent,
      'ram_used_mb': ramUsedMb,
      'ram_total_mb': ramTotalMb,
      'live_engine': liveEngine.toJson(),
    };
  }
}

/// Canonical multiplexed WebSocket envelope matching `MuxFrame` in Python.
class MuxFrame {
  const MuxFrame({
    required this.frameId,
    required this.type,
    required this.accountId,
    this.nodeId,
    this.seq = 0,
    required this.timestampMs,
    this.payload = const <String, dynamic>{},
  });

  final String frameId;
  final String type;
  final String accountId;
  final String? nodeId;
  final int seq;
  final int timestampMs;
  final Map<String, dynamic> payload;

  MuxFrameType? get frameType => MuxFrameType.tryFromJson(type);

  factory MuxFrame.create({
    required MuxFrameType type,
    required String accountId,
    String? nodeId,
    int seq = 0,
    Map<String, dynamic> payload = const <String, dynamic>{},
    String? frameId,
    int? timestampMs,
  }) {
    return MuxFrame(
      frameId: frameId ?? _uuid.v4().replaceAll('-', ''),
      type: type.wireValue,
      accountId: accountId,
      nodeId: nodeId,
      seq: seq,
      timestampMs: timestampMs ?? nowUtcMs(),
      payload: Map<String, dynamic>.from(payload),
    );
  }

  factory MuxFrame.fromJson(Map<String, dynamic> json) {
    final Object? rawPayload = json['payload'];
    final Map<String, dynamic> parsedPayload = rawPayload is Map<dynamic, dynamic>
        ? Map<String, dynamic>.from(rawPayload)
        : <String, dynamic>{};

    return MuxFrame(
      frameId: (json['frame_id'] ?? '').toString(),
      type: (json['type'] ?? '').toString(),
      accountId: (json['account_id'] ?? '').toString(),
      nodeId: json['node_id'] == null ? null : json['node_id'].toString(),
      seq: _asInt(json['seq']),
      timestampMs: _asInt(json['timestamp_ms']),
      payload: parsedPayload,
    );
  }

  factory MuxFrame.fromJsonString(String raw) {
    final Object? decoded = jsonDecode(raw);
    if (decoded is! Map<dynamic, dynamic>) {
      throw const FormatException('MuxFrame JSON must be an object');
    }
    return MuxFrame.fromJson(Map<String, dynamic>.from(decoded));
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'frame_id': frameId,
      'type': type,
      'account_id': accountId,
      'node_id': nodeId,
      'seq': seq,
      'timestamp_ms': timestampMs,
      'payload': payload,
    };
  }

  String toJsonString() => jsonEncode(toJson());
}

/// Workspace file descriptor matching `FileEntry` in Python.
class FileEntry {
  const FileEntry({
    required this.name,
    this.sizeBytes = 0,
    this.modifiedMs = 0,
    this.isDir = false,
    this.area = 'inbox',
  });

  final String name;
  final int sizeBytes;
  final int modifiedMs;
  final bool isDir;
  final String area;

  factory FileEntry.fromJson(Map<String, dynamic> json) {
    return FileEntry(
      name: (json['name'] ?? '').toString(),
      sizeBytes: _asInt(json['size_bytes']),
      modifiedMs: _asInt(json['modified_ms']),
      isDir: _asBool(json['is_dir']),
      area: (json['area'] ?? 'inbox').toString(),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'name': name,
      'size_bytes': sizeBytes,
      'modified_ms': modifiedMs,
      'is_dir': isDir,
      'area': area,
    };
  }
}

/// Single-use human-takeover token payload matching `TakeoverTokenResponse` in Python.
class TakeoverTokenResponse {
  const TakeoverTokenResponse({
    required this.token,
    this.expiresIn = 300,
    required this.deepLink,
    required this.liveProxyPath,
  });

  final String token;
  final int expiresIn;
  final String deepLink;
  final String liveProxyPath;

  factory TakeoverTokenResponse.fromJson(Map<String, dynamic> json) {
    return TakeoverTokenResponse(
      token: (json['token'] ?? '').toString(),
      expiresIn: _asInt(json['expires_in'], fallback: 300),
      deepLink: (json['deep_link'] ?? '').toString(),
      liveProxyPath: (json['live_proxy_path'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'token': token,
      'expires_in': expiresIn,
      'deep_link': deepLink,
      'live_proxy_path': liveProxyPath,
    };
  }
}

/// Rich Muse `delta.presentation` / file artifact attached to a chat message.
class PresentationArtifact {
  const PresentationArtifact({
    required this.kind,
    required this.title,
    this.url = '',
    this.mimeType = '',
    this.caption = '',
    this.filename = '',
    this.sizeBytes = 0,
  });

  final String kind;
  final String title;
  final String url;
  final String mimeType;
  final String caption;
  final String filename;
  final int sizeBytes;

  bool get isImage =>
      kind == 'image' ||
      mimeType.startsWith('image/') ||
      filename.toLowerCase().endsWith('.png') ||
      filename.toLowerCase().endsWith('.jpg') ||
      filename.toLowerCase().endsWith('.jpeg') ||
      filename.toLowerCase().endsWith('.webp');

  factory PresentationArtifact.fromJson(Map<String, dynamic> json) {
    return PresentationArtifact(
      kind: (json['kind'] ?? json['type'] ?? 'artifact').toString(),
      title: (json['title'] ?? json['name'] ?? json['filename'] ?? '产物卡片')
          .toString(),
      url: (json['url'] ?? json['download_url'] ?? '').toString(),
      mimeType: (json['mime_type'] ?? '').toString(),
      caption: (json['caption'] ?? json['summary'] ?? '').toString(),
      filename: (json['filename'] ?? json['name'] ?? '').toString(),
      sizeBytes: _asInt(json['size_bytes']),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'kind': kind,
      'title': title,
      'url': url,
      'mime_type': mimeType,
      'caption': caption,
      'filename': filename,
      'size_bytes': sizeBytes,
    };
  }
}

/// Normalized local chat message persisted in SQLite per `account_id` ordered by `seq`.
class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.accountId,
    required this.seq,
    required this.isUser,
    required this.content,
    required this.timestampMs,
    this.isStreaming = false,
    this.attachments = const <String>[],
    this.presentations = const <PresentationArtifact>[],
  });

  final String id;
  final String accountId;
  final int seq;
  final bool isUser;
  final String content;
  final int timestampMs;
  final bool isStreaming;
  final List<String> attachments;
  final List<PresentationArtifact> presentations;

  ChatMessage copyWith({
    String? id,
    String? accountId,
    int? seq,
    bool? isUser,
    String? content,
    int? timestampMs,
    bool? isStreaming,
    List<String>? attachments,
    List<PresentationArtifact>? presentations,
  }) {
    return ChatMessage(
      id: id ?? this.id,
      accountId: accountId ?? this.accountId,
      seq: seq ?? this.seq,
      isUser: isUser ?? this.isUser,
      content: content ?? this.content,
      timestampMs: timestampMs ?? this.timestampMs,
      isStreaming: isStreaming ?? this.isStreaming,
      attachments: attachments ?? this.attachments,
      presentations: presentations ?? this.presentations,
    );
  }

  factory ChatMessage.fromJson(Map<String, dynamic> json) {
    final Object? rawAttachments = json['attachments'];
    final List<String> parsedAttachments = rawAttachments is List<dynamic>
        ? rawAttachments.map((dynamic item) => item.toString()).toList()
        : <String>[];

    final Object? rawPresentations = json['presentations'];
    final List<PresentationArtifact> parsedPresentations =
        rawPresentations is List<dynamic>
            ? rawPresentations
                .whereType<Map<dynamic, dynamic>>()
                .map(
                  (Map<dynamic, dynamic> item) => PresentationArtifact.fromJson(
                    Map<String, dynamic>.from(item),
                  ),
                )
                .toList()
            : <PresentationArtifact>[];

    return ChatMessage(
      id: (json['id'] ?? '').toString(),
      accountId: (json['account_id'] ?? '').toString(),
      seq: _asInt(json['seq']),
      isUser: _asBool(json['is_user']),
      content: (json['content'] ?? '').toString(),
      timestampMs: _asInt(json['timestamp_ms']),
      isStreaming: _asBool(json['is_streaming']),
      attachments: parsedAttachments,
      presentations: parsedPresentations,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'account_id': accountId,
      'seq': seq,
      'is_user': isUser,
      'content': content,
      'timestamp_ms': timestampMs,
      'is_streaming': isStreaming,
      'attachments': attachments,
      'presentations': presentations
          .map((PresentationArtifact item) => item.toJson())
          .toList(),
    };
  }
}

/// Metadata returned by `GET /v1/proxy/{node_id}/live/info`.
class LiveScreenInfo {
  const LiveScreenInfo({
    required this.engine,
    this.resolution = '1280x720',
    this.fps = 15,
    this.ready = false,
    this.streamUrl = '',
    this.adbTarget = '',
  });

  final LiveEngineType engine;
  final String resolution;
  final int fps;
  final bool ready;
  final String streamUrl;
  final String adbTarget;

  factory LiveScreenInfo.fromJson(Map<String, dynamic> json) {
    return LiveScreenInfo(
      engine: LiveEngineType.fromJson(json['engine'] ?? json['live_engine']),
      resolution: (json['resolution'] ?? '720x1280').toString(),
      fps: _asInt(json['fps'], fallback: 15),
      ready: _asBool(json['ready'], fallback: true),
      streamUrl: (json['stream_url'] ?? json['ws_path'] ?? '').toString(),
      adbTarget: (json['adb_target'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'engine': engine.toJson(),
      'resolution': resolution,
      'fps': fps,
      'ready': ready,
      'stream_url': streamUrl,
      'adb_target': adbTarget,
    };
  }
}

/// Parsed deep-link target for `hubapp://takeover?account=<id>&token=<tok>`.
class TakeoverDeepLink {
  const TakeoverDeepLink({
    required this.accountId,
    required this.token,
  });

  final String accountId;
  final String token;

  static TakeoverDeepLink? tryParse(Uri uri) {
    if (uri.scheme.toLowerCase() != 'hubapp') {
      return null;
    }
    final String host = uri.host.toLowerCase();
    final String path = uri.path.toLowerCase();
    if (host != 'takeover' && path != '/takeover') {
      return null;
    }
    final String accountId =
        (uri.queryParameters['account'] ?? uri.queryParameters['account_id'] ?? '')
            .trim();
    final String token = (uri.queryParameters['token'] ?? '').trim();
    if (accountId.isEmpty || token.isEmpty) {
      return null;
    }
    return TakeoverDeepLink(accountId: accountId, token: token);
  }
}

int _asInt(Object? raw, {int fallback = 0}) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw) ?? fallback;
  return fallback;
}

double _asDouble(Object? raw, {double fallback = 0.0}) {
  if (raw is double) return raw;
  if (raw is num) return raw.toDouble();
  if (raw is String) return double.tryParse(raw) ?? fallback;
  return fallback;
}

bool _asBool(Object? raw, {bool fallback = false}) {
  if (raw is bool) return raw;
  if (raw is int) return raw != 0;
  if (raw is String) {
    final String normalized = raw.trim().toLowerCase();
    if (normalized == 'true' || normalized == '1') return true;
    if (normalized == 'false' || normalized == '0') return false;
  }
  return fallback;
}
