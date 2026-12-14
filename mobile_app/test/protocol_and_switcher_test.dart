import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:mobile_hub_app/data/local_cache_db.dart';
import 'package:mobile_hub_app/data/mtls_client_factory.dart';
import 'package:mobile_hub_app/data/mux_ws_client.dart';
import 'package:mobile_hub_app/data/tus_file_client.dart';
import 'package:mobile_hub_app/main.dart';
import 'package:mobile_hub_app/models/protocol.dart';
import 'package:mobile_hub_app/state/hub_providers.dart';

void main() {
  group('Frozen Wire-Protocol JSON Parity', () {
    test('all enum wire values match backend/shared/protocol.py verbatim', () {
      expect(
        PlatformType.values.map((PlatformType e) => e.toJson()).toList(),
        <String>['muse', 'gemini', 'web_app', 'android_app'],
      );
      expect(
        TierType.values.map((TierType e) => e.toJson()).toList(),
        <String>['tier1_rpc', 'tier2_web', 'tier3_android'],
      );
      expect(
        AccountHealthState.values
            .map((AccountHealthState e) => e.toJson())
            .toList(),
        <String>[
          'ACTIVE',
          'CHECKING',
          'CHALLENGE_DETECTED',
          'PAUSED_AWAITING_HUMAN',
          'HUMAN_TAKEOVER',
          'VERIFYING',
          'OFFLINE',
        ],
      );
      expect(
        LiveEngineType.values.map((LiveEngineType e) => e.toJson()).toList(),
        <String>[
          'selkies',
          'neko',
          'firefox_novnc',
          'redroid_ws_scrcpy',
          'none',
        ],
      );
      expect(
        MuxFrameType.values.map((MuxFrameType e) => e.toJson()).toList(),
        <String>[
          'subscribe',
          'chat.send',
          'clipboard.push',
          'clipboard.pull',
          'container.wake',
          'container.sleep',
          'stream.start',
          'stream.pause',
          'takeover.complete',
          'snapshot',
          'chat.delta',
          'chat.done',
          'chat.presentation',
          'clipboard.data',
          'health.update',
          'file.event',
          'stream.ready',
          'error',
        ],
      );
    });

    test('AccountNodeSummary, MuxFrame, FileEntry, TakeoverTokenResponse keys',
        () {
      const AccountNodeSummary summary = AccountNodeSummary(
        accountId: 'acc_android_01',
        alias: 'Android-ARM-01',
        platform: PlatformType.androidApp,
        tier: TierType.tier3Android,
        nodeId: 'vps-arm-01',
        region: 'US-ARM',
        egressIpMasked: '144.24.x.19',
        accentHex: '#F59E0B',
        healthState: AccountHealthState.active,
        latencyMs: 68,
        online: true,
        lastSeq: 12,
        cpuPercent: 18.5,
        ramUsedMb: 1920,
        ramTotalMb: 4096,
        liveEngine: LiveEngineType.redroidWsScrcpy,
      );
      final Map<String, dynamic> summaryJson = summary.toJson();
      expect(
        summaryJson.keys.toSet(),
        <String>{
          'account_id',
          'alias',
          'platform',
          'tier',
          'node_id',
          'region',
          'egress_ip_masked',
          'accent_hex',
          'health_state',
          'latency_ms',
          'online',
          'last_seq',
          'cpu_percent',
          'ram_used_mb',
          'ram_total_mb',
          'live_engine',
        },
      );
      final AccountNodeSummary decodedSummary =
          AccountNodeSummary.fromJson(summaryJson);
      expect(decodedSummary.accountId, 'acc_android_01');
      expect(decodedSummary.tier, TierType.tier3Android);
      expect(decodedSummary.liveEngine, LiveEngineType.redroidWsScrcpy);

      final MuxFrame frame = MuxFrame.create(
        type: MuxFrameType.chatDelta,
        accountId: 'acc_muse_01',
        nodeId: 'vps-us-01',
        seq: 7,
        payload: <String, dynamic>{'delta': 'hello'},
      );
      final Map<String, dynamic> frameJson = frame.toJson();
      expect(
        frameJson.keys.toSet(),
        <String>{
          'frame_id',
          'type',
          'account_id',
          'node_id',
          'seq',
          'timestamp_ms',
          'payload',
        },
      );
      final MuxFrame decodedFrame =
          MuxFrame.fromJsonString(frame.toJsonString());
      expect(decodedFrame.type, 'chat.delta');
      expect(decodedFrame.seq, 7);
      expect(decodedFrame.payload['delta'], 'hello');

      const FileEntry file = FileEntry(
        name: 'report.pdf',
        sizeBytes: 4096,
        modifiedMs: 1730000000000,
        isDir: false,
        area: 'outbox',
      );
      expect(
        file.toJson().keys.toSet(),
        <String>{'name', 'size_bytes', 'modified_ms', 'is_dir', 'area'},
      );
      expect(FileEntry.fromJson(file.toJson()).area, 'outbox');

      const TakeoverTokenResponse tokenRes = TakeoverTokenResponse(
        token: 'tok_abc',
        expiresIn: 300,
        deepLink: 'hubapp://takeover?account=acc_web_01&token=tok_abc',
        liveProxyPath: '/v1/proxy/vps-sg-03/live/',
      );
      expect(
        tokenRes.toJson().keys.toSet(),
        <String>{'token', 'expires_in', 'deep_link', 'live_proxy_path'},
      );

      final TakeoverDeepLink? parsedLink =
          TakeoverDeepLink.tryParse(Uri.parse(tokenRes.deepLink));
      expect(parsedLink, isNotNull);
      expect(parsedLink!.accountId, 'acc_web_01');
      expect(parsedLink.token, 'tok_abc');
    });
  });

  group('Cache Isolation, Scoped Clipboard & tus 1.0.0', () {
    test('InMemoryLocalCacheDb isolates drafts & orders messages by seq',
        () async {
      final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
      await db.initialize();

      await db.saveDraft('acc_a', 'Secret draft for A');
      await db.saveDraft('acc_b', 'Separate draft for B');

      expect(await db.loadDraft('acc_a'), 'Secret draft for A');
      expect(await db.loadDraft('acc_b'), 'Separate draft for B');
      expect(() => db.saveDraft('*', 'bad'), throwsArgumentError);

      await db.upsertMessage(
        const ChatMessage(
          id: 'm2',
          accountId: 'acc_a',
          seq: 5,
          isUser: false,
          content: 'second',
          timestampMs: 200,
        ),
      );
      await db.upsertMessage(
        const ChatMessage(
          id: 'm1',
          accountId: 'acc_a',
          seq: 2,
          isUser: true,
          content: 'first',
          timestampMs: 100,
        ),
      );
      final List<ChatMessage> msgs = await db.loadMessages('acc_a');
      expect(msgs.map((ChatMessage m) => m.seq).toList(), <int>[2, 5]);
      expect(await db.getLastSeq('acc_a'), 5);
      expect(await db.loadMessages('acc_b'), isEmpty);
    });

    test('ScopedClipboardHelper rejects wildcard and pins single account_id',
        () async {
      final MuxWsClient mux = MuxWsClient();
      final ScopedClipboardHelper clip = ScopedClipboardHelper(
        muxClient: mux,
        readSystemClipboard: () async => 'clip-secret',
        writeSystemClipboard: (_) async {},
      );

      expect(
        () => clip.pushPhoneClipboardToNode(accountId: '*', nodeId: 'vps-1'),
        throwsArgumentError,
      );
      expect(
        () => clip.requestPullFromNode(accountId: '', nodeId: 'vps-1'),
        throwsArgumentError,
      );

      await clip.pushPhoneClipboardToNode(
        accountId: 'acc_muse_us_01',
        nodeId: 'vps-us-01',
      );
      expect(mux.sentFramesHistory.last.type, 'clipboard.push');
      expect(mux.sentFramesHistory.last.accountId, 'acc_muse_us_01');
      expect(mux.sentFramesHistory.last.payload['text'], 'clip-secret');
      await mux.dispose();
    });

    test('TusFileClient performs chunked tus 1.0.0 upload and Range download',
        () async {
      int serverOffset = 0;
      final List<int> receivedBytes = <int>[];
      final Uint8List payload = Uint8List.fromList(
        utf8.encode('0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ'),
      );

      final MockClient mockHttp = MockClient((http.Request req) async {
        if (req.method == 'POST' && req.url.path == '/v1/proxy/vps-1/tus') {
          expect(req.headers['Tus-Resumable'], '1.0.0');
          expect(req.headers['Upload-Length'], payload.length.toString());
          return http.Response(
            '',
            201,
            headers: <String, String>{
              'Location': '/v1/proxy/vps-1/tus/up_123',
              'Upload-Offset': '0',
            },
          );
        }
        if (req.method == 'PATCH' &&
            req.url.path == '/v1/proxy/vps-1/tus/up_123') {
          expect(req.headers['Tus-Resumable'], '1.0.0');
          expect(req.headers['Upload-Offset'], serverOffset.toString());
          receivedBytes.addAll(req.bodyBytes);
          serverOffset += req.bodyBytes.length;
          return http.Response(
            '',
            204,
            headers: <String, String>{
              'Upload-Offset': serverOffset.toString(),
            },
          );
        }
        if (req.method == 'GET' &&
            req.url.path == '/v1/proxy/vps-1/files/demo.txt') {
          final String range = req.headers['Range'] ?? 'bytes=0-9';
          final List<String> parts = range.replaceFirst('bytes=', '').split('-');
          final int start = int.parse(parts[0]);
          final int requestedEnd = int.parse(parts[1]);
          final int end = requestedEnd >= payload.length
              ? payload.length - 1
              : requestedEnd;
          final Uint8List chunk = payload.sublist(start, end + 1);
          return http.Response.bytes(
            chunk,
            206,
            headers: <String, String>{
              'Content-Range': 'bytes $start-$end/${payload.length}',
            },
          );
        }
        return http.Response('not found', 404);
      });

      final TusFileClient client = TusFileClient(
        baseUrl: 'https://hub.example.com',
        jwtToken: 'jwt_test',
        httpClient: mockHttp,
      );

      final List<TusUploadProgress> updates = await client
          .uploadBytes(
            nodeId: 'vps-1',
            filename: 'demo.txt',
            bytes: payload,
            chunkSize: 10,
          )
          .toList();

      expect(updates.last.completed, isTrue);
      expect(updates.last.bytesUploaded, payload.length);
      expect(receivedBytes, payload);

      final Uint8List downloaded = await client.downloadFile(
        nodeId: 'vps-1',
        filename: 'demo.txt',
        chunkSize: 12,
      );
      expect(downloaded, payload);
      client.close();
    });

    test(
      'snapshot replays chat.send user prompts with deduplication and stream.ready honors paused/sleeping flags',
      () async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux = MuxWsClient();
        final TusFileClient fileClient = TusFileClient(
          baseUrl: 'https://hub.example.com',
          jwtToken: '',
        );
        final ScopedClipboardHelper clip = ScopedClipboardHelper(
          muxClient: mux,
          readSystemClipboard: () async => '',
          writeSystemClipboard: (_) async {},
        );
        final HubController controller = HubController(
          cacheStore: db,
          muxClient: mux,
          fileClient: fileClient,
          clipboardHelper: clip,
        );
        await controller.initialize();

        final MuxFrame userSendFrame = MuxFrame.create(
          frameId: 'frm_user_1',
          type: MuxFrameType.chatSend,
          accountId: 'acc_muse_us_01',
          nodeId: 'vps-us-01',
          seq: 1,
          payload: <String, dynamic>{
            'text': 'Hello Muse from snapshot replay',
            'attachments': <Map<String, String>>[
              <String, String>{'name': 'spec.pdf', 'filename': 'spec.pdf'},
            ],
          },
        );
        final MuxFrame deltaFrame = MuxFrame.create(
          frameId: 'frm_delta_2',
          type: MuxFrameType.chatDelta,
          accountId: 'acc_muse_us_01',
          nodeId: 'vps-us-01',
          seq: 2,
          payload: <String, dynamic>{'delta': 'Reply chunk'},
        );
        final MuxFrame doneFrame = MuxFrame.create(
          frameId: 'frm_done_3',
          type: MuxFrameType.chatDone,
          accountId: 'acc_muse_us_01',
          nodeId: 'vps-us-01',
          seq: 3,
          payload: <String, dynamic>{'text': 'Reply chunk'},
        );

        controller.handleIncomingFrame(
          MuxFrame.create(
            type: MuxFrameType.snapshot,
            accountId: 'acc_muse_us_01',
            nodeId: 'vps-us-01',
            seq: 3,
            payload: <String, dynamic>{
              'messages': <Map<String, dynamic>>[
                userSendFrame.toJson(),
                deltaFrame.toJson(),
                doneFrame.toJson(),
              ],
            },
          ),
        );
        // Replay duplicate chat.send frame to verify idempotent deduplication.
        controller.handleIncomingFrame(userSendFrame);

        final List<ChatMessage> replayed =
            controller.state.messagesByAccount['acc_muse_us_01'] ??
                <ChatMessage>[];
        expect(replayed.length, 2);
        expect(replayed[0].isUser, isTrue);
        expect(replayed[0].seq, 1);
        expect(replayed[0].content, 'Hello Muse from snapshot replay');
        expect(replayed[0].attachments, <String>['spec.pdf']);
        expect(replayed[1].isUser, isFalse);
        expect(replayed[1].content, 'Reply chunk');

        // Active stream.ready -> isStreaming == true
        controller.handleIncomingFrame(
          MuxFrame.create(
            type: MuxFrameType.streamReady,
            accountId: 'acc_muse_us_01',
            nodeId: 'vps-us-01',
            payload: <String, dynamic>{
              'engine': 'selkies',
              'resolution': '1280x720',
              'fps': 15,
              'ready': true,
            },
          ),
        );
        expect(controller.state.liveState.isStreaming, isTrue);

        // Idle pause stream.ready -> isStreaming == false
        controller.handleIncomingFrame(
          MuxFrame.create(
            type: MuxFrameType.streamReady,
            accountId: 'acc_muse_us_01',
            nodeId: 'vps-us-01',
            payload: <String, dynamic>{
              'engine': 'selkies',
              'resolution': '1280x720',
              'fps': 15,
              'ready': false,
              'paused': true,
            },
          ),
        );
        expect(controller.state.liveState.isStreaming, isFalse);

        // Container sleep stream.ready -> isStreaming == false
        controller.handleIncomingFrame(
          MuxFrame.create(
            type: MuxFrameType.streamReady,
            accountId: 'acc_muse_us_01',
            nodeId: 'vps-us-01',
            payload: <String, dynamic>{
              'engine': 'selkies',
              'resolution': '1280x720',
              'fps': 15,
              'ready': false,
              'sleeping': true,
            },
          ),
        );
        expect(controller.state.liveState.isStreaming, isFalse);

        controller.dispose();
        fileClient.close();
        await mux.dispose();
      },
    );
  });

  group('Widget Tests: Draft Isolation, Tier 3 Android Nav & Deep-Link', () {
    Widget buildTestApp({
      required InMemoryLocalCacheDb db,
      required MuxWsClient mux,
      required List<Map<String, dynamic>> liveEvents,
    }) {
      return ProviderScope(
        overrides: <Override>[
          localCacheStoreProvider.overrideWithValue(db),
          muxWsClientProvider.overrideWithValue(mux),
          scopedClipboardProvider.overrideWithValue(
            ScopedClipboardHelper(
              muxClient: mux,
              readSystemClipboard: () async => 'phone-clip',
              writeSystemClipboard: (_) async {},
            ),
          ),
        ],
        child: MobileHubApp(
          enableDeepLinkListener: false,
          onLiveControlEvent: liveEvents.add,
        ),
      );
    }

    testWidgets(
      'isolated per-account drafts never leak across account switches',
      (WidgetTester tester) async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux = MuxWsClient();
        final List<Map<String, dynamic>> liveEvents = <Map<String, dynamic>>[];

        await tester.pumpWidget(
          buildTestApp(db: db, mux: mux, liveEvents: liveEvents),
        );
        await tester.pumpAndSettle();

        // Initially on Tier 1 Muse-US-01 (Tab 1 Chat) with thumb-zone switcher.
        expect(
          find.text('发消息给 Muse-US-01…'),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('thumb_account_switcher_btn')),
          findsOneWidget,
        );

        await tester.enterText(
          find.byKey(const ValueKey<String>('chat_input_acc_muse_us_01')),
          'Draft strictly for Muse US',
        );
        await tester.pump();

        // Switch to Tier 1 Gemini-JP-02.
        await tester.tap(
          find.byKey(const ValueKey<String>('capsule_acc_gemini_jp_02')),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('发消息给 Gemini-JP-02…'),
          findsOneWidget,
        );
        final TextField geminiField = tester.widget<TextField>(
          find.byKey(const ValueKey<String>('chat_input_acc_gemini_jp_02')),
        );
        expect(geminiField.controller?.text, isEmpty);

        await tester.enterText(
          find.byKey(const ValueKey<String>('chat_input_acc_gemini_jp_02')),
          'Draft strictly for Gemini JP',
        );
        await tester.pump();

        // Switch back to Muse-US-01 and confirm its exact draft was preserved.
        await tester.tap(
          find.byKey(const ValueKey<String>('capsule_acc_muse_us_01')),
        );
        await tester.pumpAndSettle();

        final TextField museField = tester.widget<TextField>(
          find.byKey(const ValueKey<String>('chat_input_acc_muse_us_01')),
        );
        expect(museField.controller?.text, 'Draft strictly for Muse US');
        await mux.dispose();
      },
    );

    testWidgets(
      'Tier 3 Android auto-selects Tab 2, shows Android Virtual Nav Bar, and emits android_nav events',
      (WidgetTester tester) async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux = MuxWsClient();
        final List<Map<String, dynamic>> liveEvents = <Map<String, dynamic>>[];

        await tester.pumpWidget(
          buildTestApp(db: db, mux: mux, liveEvents: liveEvents),
        );
        await tester.pumpAndSettle();

        // Scroll capsule bar to reveal and tap Tier 2 WebApp-SG-03: auto-selects Tab 2, NO Android nav bar, shows Human Takeover banner.
        final Finder webCapsule = find.byKey(
          const ValueKey<String>('capsule_acc_web_sg_03'),
        );
        await tester.scrollUntilVisible(
          webCapsule,
          200,
          scrollable: find.descendant(
            of: find.byKey(const ValueKey<String>('account_capsule_list')),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.ensureVisible(webCapsule);
        await tester.pumpAndSettle();
        await tester.tap(webCapsule);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('human_takeover_banner')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey<String>('android_virtual_nav_bar')),
          findsNothing,
        );

        // Tap one-click takeover completion button and verify takeover.complete frame.
        await tester.tap(
          find.byKey(const ValueKey<String>('takeover_complete_btn')),
        );
        await tester.pump();
        expect(
          mux.sentFramesHistory
              .any((MuxFrame f) => f.type == 'takeover.complete'),
          isTrue,
        );

        // Scroll capsule bar to reveal and tap Tier 3 Android-ARM-04.
        final Finder androidCapsule = find.byKey(
          const ValueKey<String>('capsule_acc_android_us_04'),
        );
        await tester.scrollUntilVisible(
          androidCapsule,
          200,
          scrollable: find.descendant(
            of: find.byKey(const ValueKey<String>('account_capsule_list')),
            matching: find.byType(Scrollable),
          ),
        );
        await tester.ensureVisible(androidCapsule);
        await tester.pumpAndSettle();
        await tester.tap(androidCapsule);
        await tester.pumpAndSettle();

        // Tier 3 Android MUST auto-display Android Virtual Nav Bar (返回 / 桌面 / 多任务 + 装应用).
        expect(
          find.byKey(const ValueKey<String>('android_virtual_nav_bar')),
          findsOneWidget,
        );
        expect(find.text('返回'), findsOneWidget);
        expect(find.text('桌面'), findsOneWidget);
        expect(find.text('多任务'), findsOneWidget);
        expect(find.text('装应用'), findsOneWidget);

        // Tap Back and Home buttons -> emits android_nav control payloads.
        await tester.tap(find.byKey(const ValueKey<String>('android_nav_back')));
        await tester.tap(find.byKey(const ValueKey<String>('android_nav_home')));
        await tester.pump();

        expect(liveEvents.length, greaterThanOrEqualTo(2));
        expect(liveEvents[0]['action'], 'android_nav');
        expect(liveEvents[0]['button'], 'BACK');
        expect(liveEvents[1]['action'], 'android_nav');
        expect(liveEvents[1]['button'], 'HOME');

        // Start stream, then blur Tab 2 by switching to Tab 3 -> automatic stream.pause.
        await tester.tap(
          find.byKey(const ValueKey<String>('live_stream_toggle_btn')),
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey<String>('tab_files')));
        await tester.pumpAndSettle();

        expect(
          mux.sentFramesHistory.any((MuxFrame f) => f.type == 'stream.pause'),
          isTrue,
        );
        await mux.dispose();
      },
    );

    testWidgets(
      'NODE_OFFLINE_STICKY_PINNED displays 1:1 pinning guardrail banner',
      (WidgetTester tester) async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux = MuxWsClient();
        final List<Map<String, dynamic>> liveEvents = <Map<String, dynamic>>[];

        await tester.pumpWidget(
          buildTestApp(db: db, mux: mux, liveEvents: liveEvents),
        );
        await tester.pumpAndSettle();

        final Element element = tester.element(find.byType(MobileHubApp));
        final ProviderContainer container = ProviderScope.containerOf(element);

        container.read(hubControllerProvider.notifier).handleIncomingFrame(
              MuxFrame.create(
                type: MuxFrameType.error,
                accountId: 'acc_muse_us_01',
                nodeId: 'vps-us-01',
                payload: <String, dynamic>{
                  'code': kErrorNodeOfflineStickyPinned,
                  'message': 'Pinned node vps-us-01 is offline; failover denied',
                },
              ),
            );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey<String>('sticky_pinning_banner')),
          findsOneWidget,
        );
        expect(
          find.textContaining('NODE_OFFLINE_STICKY_PINNED'),
          findsOneWidget,
        );
        await mux.dispose();
      },
    );

    testWidgets(
      'hubapp://takeover deep-link jumps directly to target account Tab 2 Live Screen',
      (WidgetTester tester) async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux = MuxWsClient();
        final List<Map<String, dynamic>> liveEvents = <Map<String, dynamic>>[];

        await tester.pumpWidget(
          buildTestApp(db: db, mux: mux, liveEvents: liveEvents),
        );
        await tester.pumpAndSettle();

        final Element element = tester.element(find.byType(MobileHubApp));
        final ProviderContainer container = ProviderScope.containerOf(element);

        final bool handled = await container
            .read(hubControllerProvider.notifier)
            .handleDeepLink(
              Uri.parse(
                'hubapp://takeover?account=acc_web_sg_03&token=one_time_tok',
              ),
            );
        await tester.pumpAndSettle();

        expect(handled, isTrue);
        final HubState hub = container.read(hubControllerProvider);
        expect(hub.activeAccountId, 'acc_web_sg_03');
        expect(hub.selectedTabIndex, 1);
        expect(hub.liveState.takeoverToken, 'one_time_tok');
        expect(
          find.byKey(const ValueKey<String>('human_takeover_banner')),
          findsOneWidget,
        );
        await mux.dispose();
      },
    );
  });

  group('Persistent Pairing Config, Auto-Connect & mTLS Factory', () {
    test(
      'importPairingJson/exportPairingJson round-trip and cold-restart persistence',
      () async {
        final InMemoryLocalCacheDb db = InMemoryLocalCacheDb();
        final MuxWsClient mux1 = MuxWsClient(
          channelFactory: (Uri uri) {
            throw StateError('offline test socket: $uri');
          },
        );
        final MockClient mockHttp = MockClient((http.Request req) async {
          if (req.method == 'GET' && req.url.path == '/v1/accounts') {
            return http.Response(
              jsonEncode(<String, dynamic>{
                'accounts': buildInitialSampleAccounts()
                    .map((AccountNodeSummary a) => a.toJson())
                    .toList(),
              }),
              200,
              headers: <String, String>{'content-type': 'application/json'},
            );
          }
          return http.Response('not found', 404);
        });
        final TusFileClient fileClient1 = TusFileClient(
          baseUrl: 'https://hub.example.com',
          jwtToken: '',
          httpClient: mockHttp,
        );
        final ScopedClipboardHelper clip1 = ScopedClipboardHelper(
          muxClient: mux1,
          readSystemClipboard: () async => '',
          writeSystemClipboard: (_) async {},
        );

        final HubController ctrl1 = HubController(
          cacheStore: db,
          muxClient: mux1,
          fileClient: fileClient1,
          clipboardHelper: clip1,
        );
        await ctrl1.initialize();

        // Import framed pairing JSON block (as printed by bootstrap_control_plane.sh).
        const String framedPairingBlock = '''
======== 手机 App 一键粘贴配对 JSON ========
{
  "control_plane_url": "https://cp.myhub.example",
  "jwt_token": "eyJhbGciOiJIUzI1NiJ9.test.sig",
  "mtls_enabled": false
}
===========================================
''';
        final HubConnectionConfig imported =
            await ctrl1.importPairingJson(framedPairingBlock);
        expect(imported.controlPlaneUrl, 'https://cp.myhub.example');
        expect(imported.jwtToken, 'eyJhbGciOiJIUzI1NiJ9.test.sig');
        expect(imported.mtlsEnabled, isFalse);

        final String exported = ctrl1.exportPairingJson();
        final Map<String, dynamic> exportedMap = Map<String, dynamic>.from(
          jsonDecode(exported) as Map<dynamic, dynamic>,
        );
        expect(exportedMap['control_plane_url'], 'https://cp.myhub.example');
        expect(exportedMap['jwt_token'], 'eyJhbGciOiJIUzI1NiJ9.test.sig');
        expect(exportedMap['mtls_enabled'], isFalse);

        // Select Tier 3 Android account + toggle AMOLED Dark theme and verify cold-restart persistence.
        expect(ctrl1.state.themeMode, ThemeMode.light);
        await ctrl1.toggleThemeMode();
        expect(ctrl1.state.themeMode, ThemeMode.dark);
        await ctrl1.selectAccount('acc_android_us_04');
        ctrl1.dispose();
        await mux1.dispose();

        final MuxWsClient mux2 = MuxWsClient(
          channelFactory: (Uri uri) {
            throw StateError('offline test socket: $uri');
          },
        );
        final TusFileClient fileClient2 = TusFileClient(
          baseUrl: 'https://hub.example.com',
          jwtToken: '',
          httpClient: mockHttp,
        );
        final ScopedClipboardHelper clip2 = ScopedClipboardHelper(
          muxClient: mux2,
          readSystemClipboard: () async => '',
          writeSystemClipboard: (_) async {},
        );
        final HubController ctrl2 = HubController(
          cacheStore: db,
          muxClient: mux2,
          fileClient: fileClient2,
          clipboardHelper: clip2,
        );
        await ctrl2.initialize();

        expect(ctrl2.state.config.controlPlaneUrl, 'https://cp.myhub.example');
        expect(ctrl2.state.config.jwtToken, 'eyJhbGciOiJIUzI1NiJ9.test.sig');
        expect(ctrl2.state.config.mtlsEnabled, isFalse);
        expect(ctrl2.state.activeAccountId, 'acc_android_us_04');
        expect(ctrl2.state.selectedTabIndex, 1);
        expect(ctrl2.state.themeMode, ThemeMode.dark);

        final MtlsTransportBundle fallbackBundle = MtlsClientFactory.create(
          mtlsEnabled: true,
          clientP12Path: '/nonexistent/client.p12',
          clientP12Password: 'secret',
        );
        expect(fallbackBundle.mtlsActive, isFalse);
        expect(fallbackBundle.errorMessage, isNotNull);
        fallbackBundle.httpClient.close();

        ctrl2.dispose();
        fileClient1.close();
        fileClient2.close();
        await mux2.dispose();
      },
    );
  });
}
