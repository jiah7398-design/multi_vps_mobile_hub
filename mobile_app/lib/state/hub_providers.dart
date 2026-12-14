import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../data/local_cache_db.dart';
import '../data/mtls_client_factory.dart';
import '../data/mux_ws_client.dart';
import '../data/tus_file_client.dart';
import '../models/protocol.dart';

const Uuid _idGen = Uuid();

const String kSettingConnectionConfig = 'hub_connection_config';
const String kSettingActiveAccountId = 'active_account_id';
const String kSettingThemeMode = 'ui_theme_mode';

/// Default seed accounts displayed on first cold boot before pairing a live Control Plane.
/// Covers Tier 1 (Muse + Gemini), Tier 2 (Universal Web Selkies), and Tier 3 (ReDroid Android).
List<AccountNodeSummary> buildInitialSampleAccounts() {
  return const <AccountNodeSummary>[
    AccountNodeSummary(
      accountId: 'acc_muse_us_01',
      alias: 'Muse-US-01',
      platform: PlatformType.muse,
      tier: TierType.tier1Rpc,
      nodeId: 'vps-us-01',
      region: 'US-West',
      egressIpMasked: '45.77.x.142',
      accentHex: '#6366F1',
      healthState: AccountHealthState.active,
      latencyMs: 42,
      online: true,
      lastSeq: 0,
      cpuPercent: 6.4,
      ramUsedMb: 412,
      ramTotalMb: 2048,
      liveEngine: LiveEngineType.selkies,
    ),
    AccountNodeSummary(
      accountId: 'acc_gemini_jp_02',
      alias: 'Gemini-JP-02',
      platform: PlatformType.gemini,
      tier: TierType.tier1Rpc,
      nodeId: 'vps-jp-02',
      region: 'JP-Tokyo',
      egressIpMasked: '139.162.x.88',
      accentHex: '#10B981',
      healthState: AccountHealthState.active,
      latencyMs: 58,
      online: true,
      lastSeq: 0,
      cpuPercent: 9.2,
      ramUsedMb: 520,
      ramTotalMb: 2048,
      liveEngine: LiveEngineType.selkies,
    ),
    AccountNodeSummary(
      accountId: 'acc_web_sg_03',
      alias: 'WebApp-SG-03',
      platform: PlatformType.webApp,
      tier: TierType.tier2Web,
      nodeId: 'vps-sg-03',
      region: 'SG',
      egressIpMasked: '172.104.x.31',
      accentHex: '#06B6D4',
      healthState: AccountHealthState.pausedAwaitingHuman,
      latencyMs: 65,
      online: true,
      lastSeq: 0,
      cpuPercent: 24.5,
      ramUsedMb: 1480,
      ramTotalMb: 4096,
      liveEngine: LiveEngineType.neko,
    ),
    AccountNodeSummary(
      accountId: 'acc_android_us_04',
      alias: 'Android-ARM-04',
      platform: PlatformType.androidApp,
      tier: TierType.tier3Android,
      nodeId: 'vps-arm-04',
      region: 'US-ARM',
      egressIpMasked: '144.24.x.19',
      accentHex: '#F59E0B',
      healthState: AccountHealthState.active,
      latencyMs: 74,
      online: true,
      lastSeq: 0,
      cpuPercent: 31.0,
      ramUsedMb: 2150,
      ramTotalMb: 4096,
      liveEngine: LiveEngineType.redroidWsScrcpy,
    ),
  ];
}

/// Control Plane pairing, `.p12` client mTLS, & Jittered Keep-Alive schedule settings.
class HubConnectionConfig {
  const HubConnectionConfig({
    this.controlPlaneUrl = 'https://hub.example.com',
    this.jwtToken = '',
    this.mtlsEnabled = true,
    this.clientCertDn = '',
    this.clientP12Path = '',
    this.clientP12Password = '',
    this.keepAliveStart = '08:30',
    this.keepAliveEnd = '22:00',
    this.jitterMinMinutes = 30,
    this.jitterMaxMinutes = 90,
  });

  final String controlPlaneUrl;
  final String jwtToken;
  final bool mtlsEnabled;
  final String clientCertDn;
  final String clientP12Path;
  final String clientP12Password;
  final String keepAliveStart;
  final String keepAliveEnd;
  final int jitterMinMinutes;
  final int jitterMaxMinutes;

  HubConnectionConfig copyWith({
    String? controlPlaneUrl,
    String? jwtToken,
    bool? mtlsEnabled,
    String? clientCertDn,
    String? clientP12Path,
    String? clientP12Password,
    String? keepAliveStart,
    String? keepAliveEnd,
    int? jitterMinMinutes,
    int? jitterMaxMinutes,
  }) {
    return HubConnectionConfig(
      controlPlaneUrl: controlPlaneUrl ?? this.controlPlaneUrl,
      jwtToken: jwtToken ?? this.jwtToken,
      mtlsEnabled: mtlsEnabled ?? this.mtlsEnabled,
      clientCertDn: clientCertDn ?? this.clientCertDn,
      clientP12Path: clientP12Path ?? this.clientP12Path,
      clientP12Password: clientP12Password ?? this.clientP12Password,
      keepAliveStart: keepAliveStart ?? this.keepAliveStart,
      keepAliveEnd: keepAliveEnd ?? this.keepAliveEnd,
      jitterMinMinutes: jitterMinMinutes ?? this.jitterMinMinutes,
      jitterMaxMinutes: jitterMaxMinutes ?? this.jitterMaxMinutes,
    );
  }

  factory HubConnectionConfig.fromJson(Map<String, dynamic> json) {
    final Object? rawMtls = json['mtls_enabled'] ?? json['mtlsEnabled'];
    final bool parsedMtls = rawMtls is bool
        ? rawMtls
        : (rawMtls?.toString().toLowerCase() != 'false');
    final Object? rawMin =
        json['jitter_min_minutes'] ?? json['jitterMinMinutes'];
    final Object? rawMax =
        json['jitter_max_minutes'] ?? json['jitterMaxMinutes'];

    return HubConnectionConfig(
      controlPlaneUrl:
          (json['control_plane_url'] ?? json['controlPlaneUrl'] ?? 'https://hub.example.com')
              .toString()
              .trim(),
      jwtToken: (json['jwt_token'] ?? json['jwtToken'] ?? '').toString().trim(),
      mtlsEnabled: parsedMtls,
      clientCertDn:
          (json['client_cert_dn'] ?? json['clientCertDn'] ?? '').toString(),
      clientP12Path:
          (json['client_p12_path'] ?? json['clientP12Path'] ?? '').toString(),
      clientP12Password:
          (json['client_p12_password'] ?? json['clientP12Password'] ?? '')
              .toString(),
      keepAliveStart:
          (json['keep_alive_start'] ?? json['keepAliveStart'] ?? '08:30')
              .toString(),
      keepAliveEnd:
          (json['keep_alive_end'] ?? json['keepAliveEnd'] ?? '22:00')
              .toString(),
      jitterMinMinutes: rawMin is num
          ? rawMin.toInt()
          : (int.tryParse((rawMin ?? '').toString()) ?? 30),
      jitterMaxMinutes: rawMax is num
          ? rawMax.toInt()
          : (int.tryParse((rawMax ?? '').toString()) ?? 90),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'control_plane_url': controlPlaneUrl,
      'jwt_token': jwtToken,
      'mtls_enabled': mtlsEnabled,
      'client_cert_dn': clientCertDn,
      'client_p12_path': clientP12Path,
      'client_p12_password': clientP12Password,
      'keep_alive_start': keepAliveStart,
      'keep_alive_end': keepAliveEnd,
      'jitter_min_minutes': jitterMinMinutes,
      'jitter_max_minutes': jitterMaxMinutes,
    };
  }
}

/// Banner model displayed when Control Plane enforces 1:1 Sticky Pinning on an offline node.
class StickyPinningAlert {
  const StickyPinningAlert({
    required this.accountId,
    required this.nodeId,
    required this.code,
    required this.message,
    required this.timestampMs,
  });

  final String accountId;
  final String nodeId;
  final String code;
  final String message;
  final int timestampMs;
}

/// State of the active Tab 2 Live Screen session (Tier 2 Web or Tier 3 Android).
class LiveSessionState {
  const LiveSessionState({
    this.isStreaming = false,
    this.fps = 15,
    this.takeoverToken,
    this.info,
    this.lastActionFeedback = '',
  });

  final bool isStreaming;
  final int fps;
  final String? takeoverToken;
  final LiveScreenInfo? info;
  final String lastActionFeedback;

  LiveSessionState copyWith({
    bool? isStreaming,
    int? fps,
    String? takeoverToken,
    bool clearTakeoverToken = false,
    LiveScreenInfo? info,
    bool clearInfo = false,
    String? lastActionFeedback,
  }) {
    return LiveSessionState(
      isStreaming: isStreaming ?? this.isStreaming,
      fps: fps ?? this.fps,
      takeoverToken:
          clearTakeoverToken ? null : (takeoverToken ?? this.takeoverToken),
      info: clearInfo ? null : (info ?? this.info),
      lastActionFeedback: lastActionFeedback ?? this.lastActionFeedback,
    );
  }
}

/// Immutable root state for the Multi-VPS Multi-Account Mobile Hub.
class HubState {
  const HubState({
    this.accounts = const <AccountNodeSummary>[],
    this.activeAccountId,
    this.selectedTabIndex = 0,
    this.connectionState = MuxConnectionState.disconnected,
    this.config = const HubConnectionConfig(),
    this.messagesByAccount = const <String, List<ChatMessage>>{},
    this.draftsByAccount = const <String, String>{},
    this.filesByAccount = const <String, List<FileEntry>>{},
    this.clipboardByAccount = const <String, String>{},
    this.uploadProgress,
    this.liveState = const LiveSessionState(),
    this.stickyPinningAlert,
    this.noticeMessage,
    this.isBusy = false,
    this.themeMode = ThemeMode.light,
  });

  final List<AccountNodeSummary> accounts;
  final String? activeAccountId;
  final int selectedTabIndex;
  final MuxConnectionState connectionState;
  final HubConnectionConfig config;
  final Map<String, List<ChatMessage>> messagesByAccount;
  final Map<String, String> draftsByAccount;
  final Map<String, List<FileEntry>> filesByAccount;
  final Map<String, String> clipboardByAccount;
  final TusUploadProgress? uploadProgress;
  final LiveSessionState liveState;
  final StickyPinningAlert? stickyPinningAlert;
  final String? noticeMessage;
  final bool isBusy;
  final ThemeMode themeMode;

  AccountNodeSummary? get activeAccount {
    if (accounts.isEmpty) {
      return null;
    }
    if (activeAccountId == null) {
      return accounts.first;
    }
    for (final AccountNodeSummary item in accounts) {
      if (item.accountId == activeAccountId) {
        return item;
      }
    }
    return accounts.first;
  }

  List<ChatMessage> get activeMessages {
    final AccountNodeSummary? acc = activeAccount;
    if (acc == null) return const <ChatMessage>[];
    return messagesByAccount[acc.accountId] ?? const <ChatMessage>[];
  }

  String get activeDraft {
    final AccountNodeSummary? acc = activeAccount;
    if (acc == null) return '';
    return draftsByAccount[acc.accountId] ?? '';
  }

  List<FileEntry> get activeFiles {
    final AccountNodeSummary? acc = activeAccount;
    if (acc == null) return const <FileEntry>[];
    return filesByAccount[acc.accountId] ?? const <FileEntry>[];
  }

  String? get activeClipboardText {
    final AccountNodeSummary? acc = activeAccount;
    if (acc == null) return null;
    return clipboardByAccount[acc.accountId];
  }

  HubState copyWith({
    List<AccountNodeSummary>? accounts,
    String? activeAccountId,
    int? selectedTabIndex,
    MuxConnectionState? connectionState,
    HubConnectionConfig? config,
    Map<String, List<ChatMessage>>? messagesByAccount,
    Map<String, String>? draftsByAccount,
    Map<String, List<FileEntry>>? filesByAccount,
    Map<String, String>? clipboardByAccount,
    TusUploadProgress? uploadProgress,
    bool clearUploadProgress = false,
    LiveSessionState? liveState,
    StickyPinningAlert? stickyPinningAlert,
    bool clearStickyPinningAlert = false,
    String? noticeMessage,
    bool clearNoticeMessage = false,
    bool? isBusy,
    ThemeMode? themeMode,
  }) {
    return HubState(
      accounts: accounts ?? this.accounts,
      activeAccountId: activeAccountId ?? this.activeAccountId,
      selectedTabIndex: selectedTabIndex ?? this.selectedTabIndex,
      connectionState: connectionState ?? this.connectionState,
      config: config ?? this.config,
      messagesByAccount: messagesByAccount ?? this.messagesByAccount,
      draftsByAccount: draftsByAccount ?? this.draftsByAccount,
      filesByAccount: filesByAccount ?? this.filesByAccount,
      clipboardByAccount: clipboardByAccount ?? this.clipboardByAccount,
      uploadProgress:
          clearUploadProgress ? null : (uploadProgress ?? this.uploadProgress),
      liveState: liveState ?? this.liveState,
      stickyPinningAlert: clearStickyPinningAlert
          ? null
          : (stickyPinningAlert ?? this.stickyPinningAlert),
      noticeMessage:
          clearNoticeMessage ? null : (noticeMessage ?? this.noticeMessage),
      isBusy: isBusy ?? this.isBusy,
      themeMode: themeMode ?? this.themeMode,
    );
  }
}

/// Core Riverpod controller orchestrating cache-first switching, isolated per-account
/// drafts, multiplexed WS frame handling, tus file transfers, and deep-link takeover.
class HubController extends StateNotifier<HubState> {
  HubController({
    required this.cacheStore,
    required this.muxClient,
    required this.fileClient,
    required this.clipboardHelper,
    List<AccountNodeSummary>? seedAccounts,
  })  : _seedAccounts = seedAccounts,
        super(const HubState()) {
    _frameSub = muxClient.frames.listen(handleIncomingFrame);
    _connSub = muxClient.connectionStates.listen((MuxConnectionState conn) {
      state = state.copyWith(connectionState: conn);
    });
  }

  final LocalCacheStore cacheStore;
  final MuxWsClient muxClient;
  final TusFileClient fileClient;
  final ScopedClipboardHelper clipboardHelper;
  final List<AccountNodeSummary>? _seedAccounts;

  StreamSubscription<MuxFrame>? _frameSub;
  StreamSubscription<MuxConnectionState>? _connSub;
  bool _hadCustomMtlsTransport = false;
  String _appliedMtlsSignature = '';

  String? _applyMtlsTransportIfNeeded(HubConnectionConfig cfg) {
    final String nextSig =
        '${cfg.mtlsEnabled}|${cfg.clientP12Path.trim()}|${cfg.clientP12Password}';
    final bool wantsP12 =
        cfg.mtlsEnabled && cfg.clientP12Path.trim().isNotEmpty;
    if (!wantsP12 && !_hadCustomMtlsTransport) {
      _appliedMtlsSignature = nextSig;
      return null;
    }
    if (nextSig == _appliedMtlsSignature) {
      return null;
    }
    _appliedMtlsSignature = nextSig;
    final MtlsTransportBundle bundle = MtlsClientFactory.create(
      mtlsEnabled: cfg.mtlsEnabled,
      clientP12Path: cfg.clientP12Path,
      clientP12Password: cfg.clientP12Password,
    );
    fileClient.replaceHttpClient(bundle.httpClient);
    muxClient.updateChannelFactory(bundle.wsChannelFactory);
    _hadCustomMtlsTransport = bundle.mtlsActive;
    return bundle.errorMessage;
  }

  /// Hydrates persisted config, cached accounts, messages, drafts, and file snapshots
  /// for `<30ms` cold render, then auto-connects when Control Plane URL & JWT exist.
  Future<void> initialize() async {
    await cacheStore.initialize();

    HubConnectionConfig restoredConfig = state.config;
    final String? rawSavedConfig =
        await cacheStore.loadSetting(kSettingConnectionConfig);
    if (rawSavedConfig != null && rawSavedConfig.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(rawSavedConfig);
        if (decoded is Map<dynamic, dynamic>) {
          restoredConfig = HubConnectionConfig.fromJson(
            Map<String, dynamic>.from(decoded),
          );
        }
      } catch (_) {
        // Ignore corrupted setting payload and keep defaults.
      }
    }

    _applyMtlsTransportIfNeeded(restoredConfig);
    fileClient.updateCredentials(
      baseUrl: restoredConfig.controlPlaneUrl,
      jwtToken: restoredConfig.jwtToken,
      clientCertDn:
          restoredConfig.mtlsEnabled ? restoredConfig.clientCertDn : '',
    );

    final String? savedActiveId =
        await cacheStore.loadSetting(kSettingActiveAccountId);
    final String? savedThemeRaw =
        await cacheStore.loadSetting(kSettingThemeMode);
    final ThemeMode restoredThemeMode = savedThemeRaw == 'dark'
        ? ThemeMode.dark
        : (savedThemeRaw == 'system' ? ThemeMode.system : ThemeMode.light);

    List<AccountNodeSummary> accounts = await cacheStore.loadAccounts();
    if (accounts.isEmpty) {
      accounts = _seedAccounts ?? buildInitialSampleAccounts();
      if (accounts.isNotEmpty) {
        await cacheStore.upsertAccounts(accounts);
      }
    }

    final Map<String, List<ChatMessage>> messagesMap =
        <String, List<ChatMessage>>{};
    final Map<String, String> draftsMap = <String, String>{};
    final Map<String, List<FileEntry>> filesMap = <String, List<FileEntry>>{};

    for (final AccountNodeSummary acc in accounts) {
      messagesMap[acc.accountId] = await cacheStore.loadMessages(acc.accountId);
      draftsMap[acc.accountId] = await cacheStore.loadDraft(acc.accountId);
      filesMap[acc.accountId] = await cacheStore.loadFileSnapshot(acc.accountId);
    }

    AccountNodeSummary? initialActive =
        accounts.isNotEmpty ? accounts.first : null;
    if (savedActiveId != null && savedActiveId.trim().isNotEmpty) {
      for (final AccountNodeSummary acc in accounts) {
        if (acc.accountId == savedActiveId.trim()) {
          initialActive = acc;
          break;
        }
      }
    }

    state = state.copyWith(
      config: restoredConfig,
      themeMode: restoredThemeMode,
      accounts: accounts,
      activeAccountId: initialActive?.accountId,
      selectedTabIndex: initialActive?.defaultTabIndex ?? 0,
      messagesByAccount: messagesMap,
      draftsByAccount: draftsMap,
      filesByAccount: filesMap,
    );

    if (restoredConfig.controlPlaneUrl.trim().isNotEmpty &&
        restoredConfig.jwtToken.trim().isNotEmpty) {
      await muxClient.connect(
        controlPlaneBaseUrl: restoredConfig.controlPlaneUrl,
        jwtToken: restoredConfig.jwtToken,
      );
      try {
        final List<AccountNodeSummary> remote = await fileClient.fetchAccounts();
        if (remote.isNotEmpty) {
          await cacheStore.upsertAccounts(remote);
          AccountNodeSummary targetActive = remote.first;
          final String? preferredId =
              savedActiveId ?? initialActive?.accountId;
          if (preferredId != null) {
            for (final AccountNodeSummary item in remote) {
              if (item.accountId == preferredId) {
                targetActive = item;
                break;
              }
            }
          }
          state = state.copyWith(
            accounts: remote,
            activeAccountId: targetActive.accountId,
            selectedTabIndex: targetActive.defaultTabIndex,
          );
          initialActive = targetActive;
        }
      } catch (_) {
        // Keep cached accounts rendered while offline.
      }
    }

    if (initialActive != null) {
      final int lastSeq = await cacheStore.getLastSeq(initialActive.accountId);
      muxClient.subscribeAccount(
        initialActive.accountId,
        sinceSeq: lastSeq,
        nodeId: initialActive.nodeId,
      );
    }
  }

  /// Instant `<30ms` cache-first account switcher.
  ///
  /// - Automatically pauses any previous live video stream (`stream.pause`).
  /// - Loads the target account's strictly isolated draft & cached timeline.
  /// - Auto-selects Tab 1 for `tier1_rpc`, or Tab 2 for `tier2_web` & `tier3_android`.
  Future<void> selectAccount(
    String accountId, {
    int? overrideTabIndex,
    String? takeoverToken,
  }) async {
    AccountNodeSummary? target;
    for (final AccountNodeSummary item in state.accounts) {
      if (item.accountId == accountId) {
        target = item;
        break;
      }
    }
    if (target == null) {
      return;
    }

    final bool switchingAccount = state.activeAccountId != accountId;
    if (switchingAccount) {
      muxClient.pauseActiveLiveStream(reason: 'account_switch');
    }

    final int nextTab = overrideTabIndex ?? target.defaultTabIndex;
    final List<ChatMessage> cachedMessages =
        state.messagesByAccount[accountId] ??
            await cacheStore.loadMessages(accountId);
    final String cachedDraft =
        state.draftsByAccount[accountId] ?? await cacheStore.loadDraft(accountId);
    final List<FileEntry> cachedFiles =
        state.filesByAccount[accountId] ??
            await cacheStore.loadFileSnapshot(accountId);

    final Map<String, List<ChatMessage>> nextMessages =
        Map<String, List<ChatMessage>>.from(state.messagesByAccount)
          ..[accountId] = cachedMessages;
    final Map<String, String> nextDrafts =
        Map<String, String>.from(state.draftsByAccount)
          ..[accountId] = cachedDraft;
    final Map<String, List<FileEntry>> nextFiles =
        Map<String, List<FileEntry>>.from(state.filesByAccount)
          ..[accountId] = cachedFiles;

    state = state.copyWith(
      activeAccountId: accountId,
      selectedTabIndex: nextTab,
      messagesByAccount: nextMessages,
      draftsByAccount: nextDrafts,
      filesByAccount: nextFiles,
      liveState: LiveSessionState(
        isStreaming: false,
        fps: state.liveState.fps,
        takeoverToken: takeoverToken,
      ),
      clearStickyPinningAlert: switchingAccount,
      clearNoticeMessage: true,
    );

    await cacheStore.saveSetting(kSettingActiveAccountId, accountId);

    final int sinceSeq = await cacheStore.getLastSeq(accountId);
    muxClient.subscribeAccount(
      accountId,
      sinceSeq: sinceSeq,
      nodeId: target.nodeId,
    );
  }

  /// Persists and switches between Porcelain Light and AMOLED Dark themes.
  Future<void> setThemeMode(ThemeMode mode) async {
    state = state.copyWith(themeMode: mode);
    final String wire = mode == ThemeMode.dark
        ? 'dark'
        : (mode == ThemeMode.system ? 'system' : 'light');
    await cacheStore.saveSetting(kSettingThemeMode, wire);
  }

  Future<void> toggleThemeMode() async {
    final ThemeMode next =
        state.themeMode == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark;
    await setThemeMode(next);
  }

  /// Switches cabin tab (`0`: Chat, `1`: Live Screen, `2`: Files & Node).
  /// Leaving Tab 2 immediately emits `stream.pause` to save VPS CPU & mobile data.
  void setTabIndex(int index) {
    if (index < 0 || index > 2) {
      return;
    }
    if (state.selectedTabIndex == 1 && index != 1) {
      muxClient.pauseActiveLiveStream(reason: 'tab_blur');
      state = state.copyWith(
        selectedTabIndex: index,
        liveState: state.liveState.copyWith(isStreaming: false),
      );
      return;
    }
    state = state.copyWith(selectedTabIndex: index);
  }

  /// Updates the unsent chat draft strictly for [accountId] without touching any other account.
  Future<void> updateDraft(String accountId, String draft) async {
    final Map<String, String> updated =
        Map<String, String>.from(state.draftsByAccount)..[accountId] = draft;
    state = state.copyWith(draftsByAccount: updated);
    await cacheStore.saveDraft(accountId, draft);
  }

  /// Sends the active account's draft (or [overrideText]) strictly to its pinned VPS node.
  Future<void> sendChatMessage({
    String? overrideText,
    List<String> attachments = const <String>[],
  }) async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) {
      return;
    }
    final String text = (overrideText ?? state.activeDraft).trim();
    if (text.isEmpty && attachments.isEmpty) {
      return;
    }

    final int nextLocalSeq = (await cacheStore.getLastSeq(account.accountId)) + 1;
    final ChatMessage optimistic = ChatMessage(
      id: 'local_${_idGen.v4()}',
      accountId: account.accountId,
      seq: nextLocalSeq,
      isUser: true,
      content: text,
      timestampMs: nowUtcMs(),
      isStreaming: false,
      attachments: attachments,
    );

    await cacheStore.upsertMessage(optimistic);
    await cacheStore.clearDraft(account.accountId);

    final List<ChatMessage> existing =
        List<ChatMessage>.from(state.messagesByAccount[account.accountId] ?? <ChatMessage>[])
          ..add(optimistic);
    final Map<String, List<ChatMessage>> nextMessages =
        Map<String, List<ChatMessage>>.from(state.messagesByAccount)
          ..[account.accountId] = existing;
    final Map<String, String> nextDrafts =
        Map<String, String>.from(state.draftsByAccount)
          ..[account.accountId] = '';

    state = state.copyWith(
      messagesByAccount: nextMessages,
      draftsByAccount: nextDrafts,
    );

    muxClient.sendChat(
      accountId: account.accountId,
      nodeId: account.nodeId,
      text: text,
      attachments: attachments,
    );
  }

  /// Handles `hubapp://takeover?account=<id>&token=<tok>` deep links by jumping
  /// straight to the target account's Tab 2 Live Screen with the single-use takeover token.
  Future<bool> handleDeepLink(Uri uri) async {
    final TakeoverDeepLink? parsed = TakeoverDeepLink.tryParse(uri);
    if (parsed == null) {
      return false;
    }
    await selectAccount(
      parsed.accountId,
      overrideTabIndex: 1,
      takeoverToken: parsed.token,
    );
    final AccountNodeSummary? active = state.activeAccount;
    if (active != null && active.accountId == parsed.accountId) {
      if (active.healthState == AccountHealthState.challengeDetected ||
          active.healthState == AccountHealthState.pausedAwaitingHuman) {
        _replaceAccount(
          active.copyWith(healthState: AccountHealthState.humanTakeover),
        );
      }
      startLiveStream();
      state = state.copyWith(
        noticeMessage:
            '已通过 Deep-Link 进入 [${active.alias}] 人工接管画面（一次性令牌 300s 有效）',
      );
      return true;
    }
    return false;
  }

  /// Starts Tab 2 Live Screen encoding on the pinned VPS node.
  Future<void> startLiveStream({int? fps}) async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) {
      return;
    }
    final int targetFps = fps ?? state.liveState.fps;
    final String quality = targetFps >= 30 ? 'smooth' : 'saver';
    muxClient.startLiveStream(
      accountId: account.accountId,
      nodeId: account.nodeId,
      fps: targetFps,
      quality: quality,
    );
    state = state.copyWith(
      liveState: state.liveState.copyWith(
        isStreaming: true,
        fps: targetFps,
        lastActionFeedback: '已请求启动 ${account.liveEngine.displayLabel} ($targetFps fps)',
      ),
    );
  }

  void pauseLiveStream({String reason = 'manual_pause'}) {
    muxClient.pauseActiveLiveStream(reason: reason);
    state = state.copyWith(
      liveState: state.liveState.copyWith(
        isStreaming: false,
        lastActionFeedback: '已暂停视频编码推流（后台会话保持登录）',
      ),
    );
  }

  void setLiveFps(int fps) {
    final int clamped = fps >= 30 ? 30 : 15;
    state = state.copyWith(
      liveState: state.liveState.copyWith(fps: clamped),
    );
    if (state.liveState.isStreaming) {
      startLiveStream(fps: clamped);
    }
  }

  /// Requests a 300s single-use takeover token via REST when entering human takeover from in-app.
  Future<TakeoverTokenResponse?> requestTakeoverTokenForActive() async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return null;
    try {
      final TakeoverTokenResponse tokenRes =
          await fileClient.requestTakeoverToken(account.accountId);
      state = state.copyWith(
        liveState: state.liveState.copyWith(takeoverToken: tokenRes.token),
        noticeMessage: '已签发一次性接管令牌 (${tokenRes.expiresIn}s 有效)',
      );
      return tokenRes;
    } catch (error) {
      state = state.copyWith(noticeMessage: '签发接管令牌失败: $error');
      return null;
    }
  }

  /// Emits `takeover.complete` after the user completes login/2FA in Tab 2 Live Screen.
  void completeHumanTakeover() {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    muxClient.sendTakeoverComplete(
      accountId: account.accountId,
      nodeId: account.nodeId,
    );
    _replaceAccount(
      account.copyWith(healthState: AccountHealthState.verifying),
    );
    state = state.copyWith(
      liveState: state.liveState.copyWith(
        clearTakeoverToken: true,
        lastActionFeedback: '已通知节点刷新凭证并恢复合规保活',
      ),
      noticeMessage: '已提交 [${account.alias}] 凭证刷新指令，正在校验登录态…',
    );
  }

  /// Explicit Scoped Clipboard Push: Phone -> Current Pinned Node ONLY.
  Future<void> pushClipboardToCurrentNode({String? overrideText}) async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    final String text = await clipboardHelper.pushPhoneClipboardToNode(
      accountId: account.accountId,
      nodeId: account.nodeId,
      overrideText: overrideText,
    );
    final Map<String, String> nextClip =
        Map<String, String>.from(state.clipboardByAccount)
          ..[account.accountId] = text;
    state = state.copyWith(
      clipboardByAccount: nextClip,
      noticeMessage: '已定向推送剪贴板至 [${account.alias} @ ${account.nodeId}]（绝不广播）',
    );
  }

  /// Explicit Scoped Clipboard Pull: Current Pinned Node -> Phone ONLY.
  void pullClipboardFromCurrentNode() {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    clipboardHelper.requestPullFromNode(
      accountId: account.accountId,
      nodeId: account.nodeId,
    );
    state = state.copyWith(
      noticeMessage: '正在从 [${account.alias} @ ${account.nodeId}] 定向拉取剪贴板…',
    );
  }

  /// Refreshes workspace files via `GET /v1/proxy/{node_id}/files`.
  Future<void> refreshActiveFiles() async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    try {
      final List<FileEntry> files = await fileClient.listFiles(account.nodeId);
      await cacheStore.saveFileSnapshot(account.accountId, files);
      final Map<String, List<FileEntry>> nextFiles =
          Map<String, List<FileEntry>>.from(state.filesByAccount)
            ..[account.accountId] = files;
      state = state.copyWith(filesByAccount: nextFiles);
    } catch (error) {
      state = state.copyWith(noticeMessage: '刷新文件列表失败: $error');
    }
  }

  /// Uploads bytes to the current account's pinned VPS using `tus` 1.0.0 chunked resume.
  Future<bool> uploadFileBytes({
    required String filename,
    required Uint8List bytes,
    String? resumeUploadId,
  }) async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return false;
    try {
      await for (final TusUploadProgress progress in fileClient.uploadBytes(
        nodeId: account.nodeId,
        filename: filename,
        bytes: bytes,
        resumeUploadId: resumeUploadId,
      )) {
        state = state.copyWith(uploadProgress: progress);
      }

      final FileEntry uploadedEntry = FileEntry(
        name: filename,
        sizeBytes: bytes.length,
        modifiedMs: nowUtcMs(),
        isDir: false,
        area: 'inbox',
      );
      final List<FileEntry> currentList = List<FileEntry>.from(
        state.filesByAccount[account.accountId] ?? <FileEntry>[],
      )..removeWhere((FileEntry item) => item.name == filename && item.area == 'inbox');
      currentList.insert(0, uploadedEntry);
      await cacheStore.saveFileSnapshot(account.accountId, currentList);

      final Map<String, List<FileEntry>> nextFiles =
          Map<String, List<FileEntry>>.from(state.filesByAccount)
            ..[account.accountId] = currentList;
      state = state.copyWith(
        filesByAccount: nextFiles,
        noticeMessage: state.uploadProgress?.stagedOffline == true
            ? '节点离线：文件 $filename 已在控制面暂存，节点重连后将自动投递'
            : '文件 $filename 已通过 tus 断点续传至 [${account.alias}]',
      );
      return true;
    } catch (error) {
      state = state.copyWith(noticeMessage: '文件上传失败: $error');
      return false;
    }
  }

  /// Downloads a workspace file via HTTP `Range: bytes=start-end`.
  Future<Uint8List?> downloadWorkspaceFile(FileEntry entry) async {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return null;
    try {
      final Uint8List data = await fileClient.downloadFile(
        nodeId: account.nodeId,
        filename: entry.name,
      );
      state = state.copyWith(
        noticeMessage: '已通过 Range 断点下载 ${entry.name} (${data.length} bytes)',
      );
      return data;
    } catch (error) {
      state = state.copyWith(noticeMessage: '下载 ${entry.name} 失败: $error');
      return null;
    }
  }

  void wakeCurrentContainer() {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    muxClient.wakeContainer(
      accountId: account.accountId,
      nodeId: account.nodeId,
    );
    state = state.copyWith(
      noticeMessage: '已发送容器唤醒指令至 [${account.nodeId}]',
    );
  }

  void sleepCurrentContainer() {
    final AccountNodeSummary? account = state.activeAccount;
    if (account == null) return;
    muxClient.sleepContainer(
      accountId: account.accountId,
      nodeId: account.nodeId,
    );
    state = state.copyWith(
      liveState: state.liveState.copyWith(isStreaming: false),
      noticeMessage: '已发送容器休眠指令至 [${account.nodeId}]（节省 VPS CPU/RAM）',
    );
  }

  /// Saves Control Plane URL/JWT/mTLS + Jittered Keep-Alive settings, persists to SQLite, and connects.
  Future<void> updateConnectionConfig(HubConnectionConfig nextConfig) async {
    state = state.copyWith(config: nextConfig, isBusy: true);
    await cacheStore.saveSetting(
      kSettingConnectionConfig,
      jsonEncode(nextConfig.toJson()),
    );

    final String? mtlsError = _applyMtlsTransportIfNeeded(nextConfig);
    fileClient.updateCredentials(
      baseUrl: nextConfig.controlPlaneUrl,
      jwtToken: nextConfig.jwtToken,
      clientCertDn: nextConfig.mtlsEnabled ? nextConfig.clientCertDn : '',
    );

    if (nextConfig.controlPlaneUrl.isNotEmpty &&
        nextConfig.jwtToken.isNotEmpty) {
      await muxClient.connect(
        controlPlaneBaseUrl: nextConfig.controlPlaneUrl,
        jwtToken: nextConfig.jwtToken,
      );
      try {
        final List<AccountNodeSummary> remote = await fileClient.fetchAccounts();
        if (remote.isNotEmpty) {
          await cacheStore.upsertAccounts(remote);
          final String nextActiveId =
              state.activeAccountId ?? remote.first.accountId;
          await cacheStore.saveSetting(kSettingActiveAccountId, nextActiveId);
          state = state.copyWith(
            accounts: remote,
            activeAccountId: nextActiveId,
            noticeMessage: mtlsError != null
                ? '已连接控制面（.p12 证书加载提示: $mtlsError）'
                : '已连接控制面并同步 ${remote.length} 个 1:1 绑定账号',
          );
        } else if (mtlsError != null) {
          state = state.copyWith(
            noticeMessage: '配置已保存（.p12 证书加载失败: $mtlsError）',
          );
        }
      } catch (error) {
        state = state.copyWith(
          noticeMessage: mtlsError != null
              ? '.p12 证书异常 ($mtlsError)；远程同步待连通: $error'
              : '配置已保存（远程同步待连通: $error）',
        );
      }
    } else {
      state = state.copyWith(
        noticeMessage: mtlsError != null
            ? '配置已保存（.p12 证书提示: $mtlsError）'
            : '配置已保存（离线演示模式）',
      );
    }

    state = state.copyWith(isBusy: false);
  }

  /// One-paste pairing JSON importer supporting `GET /v1/pairing-bundle` and
  /// `bootstrap_control_plane.sh` printed pairing JSON blocks.
  Future<HubConnectionConfig> importPairingJson(String rawJson) async {
    String candidate = rawJson.trim();
    if (candidate.isEmpty) {
      throw const FormatException('剪贴板为空，未检测到配对 JSON');
    }

    Object? decoded;
    try {
      decoded = jsonDecode(candidate);
    } on FormatException {
      final int firstBrace = candidate.indexOf('{');
      final int lastBrace = candidate.lastIndexOf('}');
      if (firstBrace >= 0 && lastBrace > firstBrace) {
        candidate = candidate.substring(firstBrace, lastBrace + 1);
        decoded = jsonDecode(candidate);
      } else {
        rethrow;
      }
    }

    if (decoded is! Map<dynamic, dynamic>) {
      throw const FormatException('配对内容必须是 JSON 对象');
    }
    final Map<String, dynamic> map = Map<String, dynamic>.from(decoded);
    final String url =
        (map['control_plane_url'] ?? map['controlPlaneUrl'] ?? '')
            .toString()
            .trim();
    if (url.isEmpty) {
      throw const FormatException('配对 JSON 缺少 control_plane_url 字段');
    }
    final String jwt =
        (map['jwt_token'] ?? map['jwtToken'] ?? state.config.jwtToken)
            .toString()
            .trim();
    final Object? rawMtls = map['mtls_enabled'] ?? map['mtlsEnabled'];
    final bool mtls = rawMtls is bool
        ? rawMtls
        : (rawMtls == null
            ? state.config.mtlsEnabled
            : rawMtls.toString().toLowerCase() != 'false');

    final HubConnectionConfig merged = state.config.copyWith(
      controlPlaneUrl: url,
      jwtToken: jwt,
      mtlsEnabled: mtls,
      clientCertDn: map['client_cert_dn'] != null
          ? map['client_cert_dn'].toString()
          : state.config.clientCertDn,
    );
    await updateConnectionConfig(merged);
    return merged;
  }

  /// Exports the active Control Plane pairing bundle as formatted JSON for backup or sharing.
  String exportPairingJson() {
    final Map<String, dynamic> bundle = <String, dynamic>{
      'control_plane_url': state.config.controlPlaneUrl,
      'jwt_token': state.config.jwtToken,
      'mtls_enabled': state.config.mtlsEnabled,
      'accounts_count': state.accounts.length,
    };
    return const JsonEncoder.withIndent('  ').convert(bundle);
  }

  /// Registers a strict 1:1 Account <-> VPS Node binding via `POST /v1/accounts`.
  Future<String?> registerAccountBinding(AccountNodeSummary account) async {
    // Local 1:1 guard before hitting Control Plane.
    for (final AccountNodeSummary existing in state.accounts) {
      if (existing.accountId == account.accountId &&
          existing.nodeId != account.nodeId) {
        return '拒绝绑定：账号 ${account.accountId} 已 1:1 锁定到节点 ${existing.nodeId}';
      }
      if (existing.nodeId == account.nodeId &&
          existing.accountId != account.accountId) {
        return '拒绝绑定：节点 ${account.nodeId} 已被账号 ${existing.accountId} 独占';
      }
    }

    AccountNodeSummary committed = account;
    if (state.config.jwtToken.isNotEmpty) {
      try {
        committed = await fileClient.registerAccount(account);
      } on AccountBindingConflictException catch (conflict) {
        return '控制面 409 Conflict 拒绝交叉绑定：${conflict.message}';
      } catch (error) {
        return '注册失败: $error';
      }
    }

    await cacheStore.upsertAccount(committed);
    final List<AccountNodeSummary> nextAccounts =
        List<AccountNodeSummary>.from(state.accounts)
          ..removeWhere(
            (AccountNodeSummary item) => item.accountId == committed.accountId,
          )
          ..add(committed);
    state = state.copyWith(
      accounts: nextAccounts,
      noticeMessage: '已建立 1:1 专属绑定：${committed.alias} ↔ ${committed.nodeId}',
    );
    return null;
  }

  void dismissStickyPinningAlert() {
    state = state.copyWith(clearStickyPinningAlert: true);
  }

  void clearNotice() {
    state = state.copyWith(clearNoticeMessage: true);
  }

  /// Processes inbound `MuxFrame` messages from the Control Plane.
  void handleIncomingFrame(MuxFrame frame) {
    final MuxFrameType? kind = frame.frameType;
    if (kind == null) {
      return;
    }

    switch (kind) {
      case MuxFrameType.snapshot:
        _handleSnapshotFrame(frame);
        break;
      case MuxFrameType.chatSend:
        _handleChatSendFrame(frame);
        break;
      case MuxFrameType.chatDelta:
        _handleChatDeltaFrame(frame);
        break;
      case MuxFrameType.chatPresentation:
        _handleChatPresentationFrame(frame);
        break;
      case MuxFrameType.chatDone:
        _handleChatDoneFrame(frame);
        break;
      case MuxFrameType.clipboardData:
        _handleClipboardDataFrame(frame);
        break;
      case MuxFrameType.healthUpdate:
        _handleHealthUpdateFrame(frame);
        break;
      case MuxFrameType.fileEvent:
        _handleFileEventFrame(frame);
        break;
      case MuxFrameType.streamReady:
        _handleStreamReadyFrame(frame);
        break;
      case MuxFrameType.error:
        _handleErrorFrame(frame);
        break;
      default:
        break;
    }
  }

  void _handleSnapshotFrame(MuxFrame frame) {
    final Object? rawAccount = frame.payload['account'];
    if (rawAccount is Map<dynamic, dynamic>) {
      final AccountNodeSummary updated = AccountNodeSummary.fromJson(
        Map<String, dynamic>.from(rawAccount),
      );
      _replaceAccount(updated);
      unawaited(cacheStore.upsertAccount(updated));
    }

    final Object? rawMessages = frame.payload['messages'];
    if (rawMessages is List<dynamic>) {
      for (final dynamic item in rawMessages) {
        if (item is Map<dynamic, dynamic>) {
          final Map<String, dynamic> map = Map<String, dynamic>.from(item);
          if (map.containsKey('frame_id') && map.containsKey('type')) {
            handleIncomingFrame(MuxFrame.fromJson(map));
          } else {
            final ChatMessage msg = ChatMessage.fromJson(map);
            _upsertLocalMessage(msg);
          }
        }
      }
    }
  }

  void _handleChatSendFrame(MuxFrame frame) {
    final String text =
        (frame.payload['text'] ?? frame.payload['content'] ?? '').toString();
    final List<String> attachments = <String>[];
    final Object? rawAtts = frame.payload['attachments'];
    if (rawAtts is List<dynamic>) {
      for (final dynamic item in rawAtts) {
        if (item is Map<dynamic, dynamic>) {
          final String name =
              (item['name'] ?? item['filename'] ?? '').toString().trim();
          if (name.isNotEmpty) {
            attachments.add(name);
          }
        } else if (item != null) {
          final String name = item.toString().trim();
          if (name.isNotEmpty) {
            attachments.add(name);
          }
        }
      }
    }
    if (text.isEmpty && attachments.isEmpty) {
      return;
    }

    final String canonicalId = frame.frameId.isNotEmpty
        ? 'user_${frame.accountId}_${frame.frameId}'
        : 'user_${frame.accountId}_${frame.seq}_${frame.timestampMs}';

    final List<ChatMessage> list = List<ChatMessage>.from(
      state.messagesByAccount[frame.accountId] ?? <ChatMessage>[],
    );

    final int existingIdx = list.indexWhere((ChatMessage item) {
      if (item.id == canonicalId) return true;
      if (item.isUser && frame.seq > 0 && item.seq == frame.seq) return true;
      if (item.isUser &&
          item.id.startsWith('local_') &&
          item.content == text) {
        return true;
      }
      return false;
    });

    final ChatMessage msg = ChatMessage(
      id: existingIdx >= 0 ? list[existingIdx].id : canonicalId,
      accountId: frame.accountId,
      seq: frame.seq > 0
          ? frame.seq
          : (existingIdx >= 0 ? list[existingIdx].seq : 0),
      isUser: true,
      content: text,
      timestampMs: frame.timestampMs > 0
          ? frame.timestampMs
          : (existingIdx >= 0 ? list[existingIdx].timestampMs : nowUtcMs()),
      isStreaming: false,
      attachments: attachments.isNotEmpty
          ? attachments
          : (existingIdx >= 0
              ? list[existingIdx].attachments
              : const <String>[]),
    );

    if (existingIdx >= 0) {
      list[existingIdx] = msg;
    } else {
      list.add(msg);
    }
    list.sort((ChatMessage a, ChatMessage b) {
      final int bySeq = a.seq.compareTo(b.seq);
      if (bySeq != 0) return bySeq;
      return a.timestampMs.compareTo(b.timestampMs);
    });
    _setAccountMessages(frame.accountId, list, persistMessage: msg);
  }

  void _handleChatDeltaFrame(MuxFrame frame) {
    final String delta = (frame.payload['delta'] ??
            frame.payload['text'] ??
            frame.payload['content'] ??
            '')
        .toString();
    if (delta.isEmpty) {
      return;
    }
    final List<ChatMessage> list = List<ChatMessage>.from(
      state.messagesByAccount[frame.accountId] ?? <ChatMessage>[],
    );

    if (list.isNotEmpty && !list.last.isUser && list.last.isStreaming) {
      final ChatMessage updated = list.last.copyWith(
        content: '${list.last.content}$delta',
        seq: frame.seq > list.last.seq ? frame.seq : list.last.seq,
        timestampMs: frame.timestampMs,
      );
      list[list.length - 1] = updated;
      _setAccountMessages(frame.accountId, list, persistMessage: updated);
    } else {
      final ChatMessage created = ChatMessage(
        id: 'stream_${frame.accountId}_${frame.seq}_${frame.frameId}',
        accountId: frame.accountId,
        seq: frame.seq,
        isUser: false,
        content: delta,
        timestampMs: frame.timestampMs,
        isStreaming: true,
      );
      list.add(created);
      _setAccountMessages(frame.accountId, list, persistMessage: created);
    }
  }

  void _handleChatPresentationFrame(MuxFrame frame) {
    final List<PresentationArtifact> items = <PresentationArtifact>[];
    final Object? rawList =
        frame.payload['items'] ?? frame.payload['presentations'];
    if (rawList is List<dynamic>) {
      for (final dynamic entry in rawList) {
        if (entry is Map<dynamic, dynamic>) {
          items.add(
            PresentationArtifact.fromJson(Map<String, dynamic>.from(entry)),
          );
        }
      }
    } else if (frame.payload.isNotEmpty) {
      items.add(PresentationArtifact.fromJson(frame.payload));
    }
    if (items.isEmpty) {
      return;
    }

    final List<ChatMessage> list = List<ChatMessage>.from(
      state.messagesByAccount[frame.accountId] ?? <ChatMessage>[],
    );
    if (list.isNotEmpty && !list.last.isUser && list.last.isStreaming) {
      final ChatMessage updated = list.last.copyWith(
        presentations: <PresentationArtifact>[
          ...list.last.presentations,
          ...items,
        ],
        seq: frame.seq > list.last.seq ? frame.seq : list.last.seq,
      );
      list[list.length - 1] = updated;
      _setAccountMessages(frame.accountId, list, persistMessage: updated);
    } else {
      final ChatMessage created = ChatMessage(
        id: 'pres_${frame.accountId}_${frame.seq}_${frame.frameId}',
        accountId: frame.accountId,
        seq: frame.seq,
        isUser: false,
        content: (frame.payload['summary'] ?? '').toString(),
        timestampMs: frame.timestampMs,
        isStreaming: false,
        presentations: items,
      );
      list.add(created);
      _setAccountMessages(frame.accountId, list, persistMessage: created);
    }
  }

  void _handleChatDoneFrame(MuxFrame frame) {
    final List<ChatMessage> list = List<ChatMessage>.from(
      state.messagesByAccount[frame.accountId] ?? <ChatMessage>[],
    );
    final String finalText = (frame.payload['full_text'] ??
            frame.payload['text'] ??
            frame.payload['content'] ??
            '')
        .toString();

    if (list.isNotEmpty && !list.last.isUser && list.last.isStreaming) {
      final ChatMessage completed = list.last.copyWith(
        content: finalText.isNotEmpty ? finalText : list.last.content,
        seq: frame.seq > list.last.seq ? frame.seq : list.last.seq,
        isStreaming: false,
      );
      list[list.length - 1] = completed;
      _setAccountMessages(frame.accountId, list, persistMessage: completed);
    } else if (finalText.isNotEmpty) {
      final ChatMessage completed = ChatMessage(
        id: 'done_${frame.accountId}_${frame.seq}_${frame.frameId}',
        accountId: frame.accountId,
        seq: frame.seq,
        isUser: false,
        content: finalText,
        timestampMs: frame.timestampMs,
        isStreaming: false,
      );
      list.add(completed);
      _setAccountMessages(frame.accountId, list, persistMessage: completed);
    }
  }

  void _handleClipboardDataFrame(MuxFrame frame) {
    if (frame.accountId.trim().isEmpty || frame.accountId.trim() == '*') {
      return;
    }
    final String text =
        (frame.payload['text'] ?? frame.payload['content'] ?? '').toString();
    final Map<String, String> nextClip =
        Map<String, String>.from(state.clipboardByAccount)
          ..[frame.accountId] = text;
    state = state.copyWith(
      clipboardByAccount: nextClip,
      noticeMessage: '已拉取 [${frame.accountId}] 剪贴板内容到本机',
    );
    unawaited(
      clipboardHelper.applyPulledClipboardToPhone(
        accountId: frame.accountId,
        text: text,
      ),
    );
  }

  void _handleHealthUpdateFrame(MuxFrame frame) {
    AccountNodeSummary? target;
    for (final AccountNodeSummary item in state.accounts) {
      if (item.accountId == frame.accountId) {
        target = item;
        break;
      }
    }
    if (target == null) return;

    final AccountHealthState nextHealth = AccountHealthState.fromJson(
      frame.payload['health_state'] ?? frame.payload['state'] ?? target.healthState.wireValue,
    );
    final AccountNodeSummary updated = target.copyWith(
      healthState: nextHealth,
      online: frame.payload['online'] is bool
          ? frame.payload['online'] as bool
          : nextHealth != AccountHealthState.offline,
      latencyMs: frame.payload['latency_ms'] is num
          ? (frame.payload['latency_ms'] as num).toInt()
          : target.latencyMs,
      cpuPercent: frame.payload['cpu_percent'] is num
          ? (frame.payload['cpu_percent'] as num).toDouble()
          : target.cpuPercent,
      ramUsedMb: frame.payload['ram_used_mb'] is num
          ? (frame.payload['ram_used_mb'] as num).toInt()
          : target.ramUsedMb,
      ramTotalMb: frame.payload['ram_total_mb'] is num
          ? (frame.payload['ram_total_mb'] as num).toInt()
          : target.ramTotalMb,
    );
    _replaceAccount(updated);
    unawaited(cacheStore.upsertAccount(updated));

    if (nextHealth == AccountHealthState.challengeDetected ||
        nextHealth == AccountHealthState.pausedAwaitingHuman) {
      state = state.copyWith(
        noticeMessage:
            '⚠ [${updated.alias}] 触发登录/安全校验，已自动熔断暂停保活，请切至 Tab 2 人工接管',
      );
    }
  }

  void _handleFileEventFrame(MuxFrame frame) {
    final String filename =
        (frame.payload['filename'] ?? frame.payload['name'] ?? '').toString();
    if (filename.isEmpty) {
      return;
    }
    final FileEntry entry = FileEntry(
      name: filename,
      sizeBytes: frame.payload['size_bytes'] is num
          ? (frame.payload['size_bytes'] as num).toInt()
          : 0,
      modifiedMs: frame.timestampMs,
      isDir: false,
      area: (frame.payload['area'] ?? 'inbox').toString(),
    );
    final List<FileEntry> current = List<FileEntry>.from(
      state.filesByAccount[frame.accountId] ?? <FileEntry>[],
    )..removeWhere((FileEntry e) => e.name == entry.name && e.area == entry.area);
    current.insert(0, entry);
    final Map<String, List<FileEntry>> nextFiles =
        Map<String, List<FileEntry>>.from(state.filesByAccount)
          ..[frame.accountId] = current;
    state = state.copyWith(filesByAccount: nextFiles);
    unawaited(cacheStore.saveFileSnapshot(frame.accountId, current));
  }

  void _handleStreamReadyFrame(MuxFrame frame) {
    final LiveScreenInfo info = LiveScreenInfo.fromJson(frame.payload);
    final bool isPaused = frame.payload['paused'] == true;
    final bool isSleeping = frame.payload['sleeping'] == true;
    final bool active = info.ready && !isPaused && !isSleeping;
    if (frame.accountId == state.activeAccountId) {
      final String feedback;
      if (isSleeping) {
        feedback = '容器已休眠（${info.engine.displayLabel} 已停止编码）';
      } else if (isPaused || !active) {
        feedback = '视频编码已暂停（后台会话保持登录）';
      } else {
        feedback =
            '画面就绪：${info.engine.displayLabel} · ${info.resolution} @ ${info.fps}fps';
      }
      state = state.copyWith(
        liveState: state.liveState.copyWith(
          isStreaming: active,
          fps: info.fps,
          info: info,
          lastActionFeedback: feedback,
        ),
      );
    }
  }

  void _handleErrorFrame(MuxFrame frame) {
    final String code = (frame.payload['code'] ?? 'ERROR').toString();
    final String message = (frame.payload['message'] ?? '控制面返回错误').toString();

    if (code == kErrorNodeOfflineStickyPinned) {
      final String nodeId =
          frame.nodeId ?? state.activeAccount?.nodeId ?? 'pinned-node';
      state = state.copyWith(
        stickyPinningAlert: StickyPinningAlert(
          accountId: frame.accountId,
          nodeId: nodeId,
          code: code,
          message: message,
          timestampMs: frame.timestampMs,
        ),
      );
      return;
    }

    state = state.copyWith(noticeMessage: '[$code] $message');
  }

  void _upsertLocalMessage(ChatMessage msg) {
    final List<ChatMessage> list = List<ChatMessage>.from(
      state.messagesByAccount[msg.accountId] ?? <ChatMessage>[],
    )..removeWhere((ChatMessage item) => item.id == msg.id);
    list.add(msg);
    list.sort((ChatMessage a, ChatMessage b) {
      final int bySeq = a.seq.compareTo(b.seq);
      if (bySeq != 0) return bySeq;
      return a.timestampMs.compareTo(b.timestampMs);
    });
    _setAccountMessages(msg.accountId, list, persistMessage: msg);
  }

  void _setAccountMessages(
    String accountId,
    List<ChatMessage> messages, {
    ChatMessage? persistMessage,
  }) {
    final Map<String, List<ChatMessage>> next =
        Map<String, List<ChatMessage>>.from(state.messagesByAccount)
          ..[accountId] = messages;
    state = state.copyWith(messagesByAccount: next);
    if (persistMessage != null) {
      unawaited(cacheStore.upsertMessage(persistMessage));
    }
  }

  void _replaceAccount(AccountNodeSummary updated) {
    final List<AccountNodeSummary> next = state.accounts
        .map(
          (AccountNodeSummary item) =>
              item.accountId == updated.accountId ? updated : item,
        )
        .toList();
    state = state.copyWith(accounts: next);
  }

  @override
  void dispose() {
    unawaited(_frameSub?.cancel());
    unawaited(_connSub?.cancel());
    super.dispose();
  }
}

/// Overridable data-layer Riverpod providers.
final Provider<LocalCacheStore> localCacheStoreProvider =
    Provider<LocalCacheStore>((Ref ref) {
  final SqliteLocalCacheDb store = SqliteLocalCacheDb();
  ref.onDispose(() {
    unawaited(store.close());
  });
  return store;
});

final Provider<MuxWsClient> muxWsClientProvider =
    Provider<MuxWsClient>((Ref ref) {
  final MuxWsClient client = MuxWsClient();
  ref.onDispose(() {
    unawaited(client.dispose());
  });
  return client;
});

final Provider<TusFileClient> tusFileClientProvider =
    Provider<TusFileClient>((Ref ref) {
  final TusFileClient client = TusFileClient(
    baseUrl: 'https://hub.example.com',
    jwtToken: '',
  );
  ref.onDispose(client.close);
  return client;
});

final Provider<ScopedClipboardHelper> scopedClipboardProvider =
    Provider<ScopedClipboardHelper>((Ref ref) {
  return ScopedClipboardHelper(
    muxClient: ref.watch(muxWsClientProvider),
  );
});

final StateNotifierProvider<HubController, HubState> hubControllerProvider =
    StateNotifierProvider<HubController, HubState>((Ref ref) {
  final HubController controller = HubController(
    cacheStore: ref.watch(localCacheStoreProvider),
    muxClient: ref.watch(muxWsClientProvider),
    fileClient: ref.watch(tusFileClientProvider),
    clipboardHelper: ref.watch(scopedClipboardProvider),
  );
  unawaited(controller.initialize());
  return controller;
});
