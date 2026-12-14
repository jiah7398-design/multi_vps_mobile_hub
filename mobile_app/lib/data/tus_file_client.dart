import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import '../models/protocol.dart';
import 'mux_ws_client.dart';

const String kTusResumableVersion = '1.0.0';
const int kDefaultTusChunkSizeBytes = 256 * 1024; // 256 KiB

/// Exception thrown when Control Plane rejects a 1:1 Account<->Node binding conflict (HTTP 409).
class AccountBindingConflictException implements Exception {
  const AccountBindingConflictException(this.message);

  final String message;

  @override
  String toString() => 'AccountBindingConflictException: $message';
}

/// General Control Plane HTTP/tus error.
class ControlPlaneHttpException implements Exception {
  const ControlPlaneHttpException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  @override
  String toString() => 'ControlPlaneHttpException($statusCode): $message';
}

/// Incremental byte-progress snapshot for a `tus` 1.0.0 resumable upload.
class TusUploadProgress {
  const TusUploadProgress({
    required this.uploadId,
    required this.filename,
    required this.bytesUploaded,
    required this.totalBytes,
    required this.completed,
    this.stagedOffline = false,
  });

  final String uploadId;
  final String filename;
  final int bytesUploaded;
  final int totalBytes;
  final bool completed;
  final bool stagedOffline;

  double get fraction {
    if (totalBytes <= 0) {
      return completed ? 1.0 : 0.0;
    }
    final double ratio = bytesUploaded / totalBytes;
    if (ratio < 0.0) return 0.0;
    if (ratio > 1.0) return 1.0;
    return ratio;
  }
}

/// REST, `tus` 1.0.0 resumable upload, and HTTP Range download client talking to
/// the Northbound Control Plane HTTPS gateway.
class TusFileClient {
  TusFileClient({
    required String baseUrl,
    required String jwtToken,
    String clientCertDn = '',
    http.Client? httpClient,
  })  : _baseUrl = _normalizeBaseUrl(baseUrl),
        _jwtToken = jwtToken.trim(),
        _clientCertDn = clientCertDn.trim(),
        _http = httpClient ?? http.Client(),
        _ownsClient = httpClient == null;

  String _baseUrl;
  String _jwtToken;
  String _clientCertDn;
  http.Client _http;
  bool _ownsClient;

  String get baseUrl => _baseUrl;

  String get jwtToken => _jwtToken;

  void updateCredentials({
    required String baseUrl,
    required String jwtToken,
    String clientCertDn = '',
  }) {
    _baseUrl = _normalizeBaseUrl(baseUrl);
    _jwtToken = jwtToken.trim();
    _clientCertDn = clientCertDn.trim();
  }

  /// Replaces the underlying HTTP client (e.g. when enabling or clearing `.p12` mTLS).
  void replaceHttpClient(http.Client nextClient, {bool ownsClient = true}) {
    if (_ownsClient && !identical(_http, nextClient)) {
      _http.close();
    }
    _http = nextClient;
    _ownsClient = ownsClient;
  }

  static String _normalizeBaseUrl(String raw) {
    return raw.trim().replaceAll(RegExp(r'/+$'), '');
  }

  Map<String, String> _authHeaders([Map<String, String>? extra]) {
    final Map<String, String> headers = <String, String>{
      if (_jwtToken.isNotEmpty) 'Authorization': 'Bearer $_jwtToken',
      if (_clientCertDn.isNotEmpty) 'X-Client-Cert-DN': _clientCertDn,
    };
    if (extra != null) {
      headers.addAll(extra);
    }
    return headers;
  }

  Uri _endpoint(String path, [Map<String, String>? query]) {
    final Uri parsed = Uri.parse('$_baseUrl$path');
    if (query == null || query.isEmpty) {
      return parsed;
    }
    return parsed.replace(queryParameters: query);
  }

  /// `GET /v1/accounts`
  Future<List<AccountNodeSummary>> fetchAccounts() async {
    final http.Response res = await _http.get(
      _endpoint('/v1/accounts'),
      headers: _authHeaders(),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ControlPlaneHttpException(res.statusCode, res.body);
    }
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map<dynamic, dynamic>) {
      return <AccountNodeSummary>[];
    }
    final Object? rawList = decoded['accounts'];
    if (rawList is! List<dynamic>) {
      return <AccountNodeSummary>[];
    }
    return rawList
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (Map<dynamic, dynamic> item) => AccountNodeSummary.fromJson(
            Map<String, dynamic>.from(item),
          ),
        )
        .toList();
  }

  /// `POST /v1/accounts` — enforces 1:1 sticky pinning; throws [AccountBindingConflictException] on 409.
  Future<AccountNodeSummary> registerAccount(AccountNodeSummary account) async {
    final http.Response res = await _http.post(
      _endpoint('/v1/accounts'),
      headers: _authHeaders(<String, String>{
        'Content-Type': 'application/json',
      }),
      body: jsonEncode(account.toJson()),
    );
    if (res.statusCode == 409) {
      throw AccountBindingConflictException(
        res.body.isNotEmpty ? res.body : '1:1 Account<->Node binding conflict',
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ControlPlaneHttpException(res.statusCode, res.body);
    }
    final Object? decoded = jsonDecode(res.body);
    if (decoded is Map<dynamic, dynamic>) {
      return AccountNodeSummary.fromJson(Map<String, dynamic>.from(decoded));
    }
    return account;
  }

  /// `POST /v1/accounts/{account_id}/takeover-token`
  Future<TakeoverTokenResponse> requestTakeoverToken(String accountId) async {
    final String encoded = Uri.encodeComponent(accountId);
    final http.Response res = await _http.post(
      _endpoint('/v1/accounts/$encoded/takeover-token'),
      headers: _authHeaders(),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ControlPlaneHttpException(res.statusCode, res.body);
    }
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map<dynamic, dynamic>) {
      throw const FormatException('Invalid TakeoverTokenResponse payload');
    }
    return TakeoverTokenResponse.fromJson(Map<String, dynamic>.from(decoded));
  }

  /// `GET /v1/proxy/{node_id}/files`
  Future<List<FileEntry>> listFiles(String nodeId) async {
    final String encoded = Uri.encodeComponent(nodeId);
    final http.Response res = await _http.get(
      _endpoint('/v1/proxy/$encoded/files'),
      headers: _authHeaders(),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ControlPlaneHttpException(res.statusCode, res.body);
    }
    final Object? decoded = jsonDecode(res.body);
    final List<dynamic> rawEntries;
    if (decoded is List<dynamic>) {
      rawEntries = decoded;
    } else if (decoded is Map<dynamic, dynamic> &&
        decoded['files'] is List<dynamic>) {
      rawEntries = decoded['files'] as List<dynamic>;
    } else {
      rawEntries = <dynamic>[];
    }
    return rawEntries
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (Map<dynamic, dynamic> item) =>
              FileEntry.fromJson(Map<String, dynamic>.from(item)),
        )
        .toList();
  }

  /// `GET /v1/proxy/{node_id}/live/info`
  Future<LiveScreenInfo> fetchLiveInfo(String nodeId) async {
    final String encoded = Uri.encodeComponent(nodeId);
    final http.Response res = await _http.get(
      _endpoint('/v1/proxy/$encoded/live/info'),
      headers: _authHeaders(),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ControlPlaneHttpException(res.statusCode, res.body);
    }
    final Object? decoded = jsonDecode(res.body);
    if (decoded is! Map<dynamic, dynamic>) {
      throw const FormatException('Invalid live/info payload');
    }
    return LiveScreenInfo.fromJson(Map<String, dynamic>.from(decoded));
  }

  /// Builds `WSS /v1/proxy/{node_id}/live/ws?token=<takeover_or_jwt>` URI.
  Uri buildLiveWsUri({
    required String nodeId,
    String? takeoverToken,
  }) {
    final String encodedNode = Uri.encodeComponent(nodeId);
    final Uri httpUri = Uri.parse('$_baseUrl/v1/proxy/$encodedNode/live/ws');
    final String wsScheme = httpUri.scheme == 'https' ? 'wss' : 'ws';
    final String token =
        (takeoverToken != null && takeoverToken.trim().isNotEmpty)
            ? takeoverToken.trim()
            : _jwtToken;
    return httpUri.replace(
      scheme: wsScheme,
      queryParameters: <String, String>{'token': token},
    );
  }

  /// Full `tus` 1.0.0 resumable chunked upload (`POST` -> `HEAD` -> `PATCH` loop)
  /// emitting live byte progress snapshots.
  Stream<TusUploadProgress> uploadBytes({
    required String nodeId,
    required String filename,
    required Uint8List bytes,
    String? resumeUploadId,
    int chunkSize = kDefaultTusChunkSizeBytes,
  }) async* {
    final String encodedNode = Uri.encodeComponent(nodeId);
    final int totalBytes = bytes.length;
    String uploadId = (resumeUploadId ?? '').trim();
    int offset = 0;
    bool stagedOffline = false;

    if (uploadId.isEmpty) {
      final String encodedFilename = base64Encode(utf8.encode(filename));
      final http.Response createRes = await _http.post(
        _endpoint('/v1/proxy/$encodedNode/tus'),
        headers: _authHeaders(<String, String>{
          'Tus-Resumable': kTusResumableVersion,
          'Upload-Length': totalBytes.toString(),
          'Upload-Metadata': 'filename $encodedFilename',
        }),
      );
      if (createRes.statusCode != 201 && createRes.statusCode != 200) {
        throw ControlPlaneHttpException(createRes.statusCode, createRes.body);
      }
      uploadId = _extractUploadId(createRes);
      stagedOffline =
          (_header(createRes.headers, 'x-staged-offline') ??
                  _header(createRes.headers, 'x-hub-staged') ??
                  '')
              .toLowerCase() ==
          'true';
      offset = _parseHeaderInt(
        _header(createRes.headers, 'upload-offset'),
        fallback: 0,
      );
    } else {
      // Resuming an existing upload: query authoritative Upload-Offset via HEAD.
      offset = await queryUploadOffset(nodeId: nodeId, uploadId: uploadId);
    }

    yield TusUploadProgress(
      uploadId: uploadId,
      filename: filename,
      bytesUploaded: offset,
      totalBytes: totalBytes,
      completed: offset >= totalBytes,
      stagedOffline: stagedOffline,
    );

    if (totalBytes == 0 || offset >= totalBytes) {
      return;
    }

    final int effectiveChunk = math.max(1, chunkSize);
    while (offset < totalBytes) {
      final int end = math.min(offset + effectiveChunk, totalBytes);
      final Uint8List slice = Uint8List.sublistView(bytes, offset, end);

      final http.Response patchRes = await _http.patch(
        _endpoint('/v1/proxy/$encodedNode/tus/${Uri.encodeComponent(uploadId)}'),
        headers: _authHeaders(<String, String>{
          'Tus-Resumable': kTusResumableVersion,
          'Upload-Offset': offset.toString(),
          'Content-Type': 'application/offset+octet-stream',
        }),
        body: slice,
      );

      if (patchRes.statusCode == 409) {
        // Offset drift after a transient network interruption: re-sync via HEAD.
        offset = await queryUploadOffset(nodeId: nodeId, uploadId: uploadId);
        continue;
      }

      if (patchRes.statusCode != 204 && patchRes.statusCode != 200) {
        throw ControlPlaneHttpException(patchRes.statusCode, patchRes.body);
      }

      if ((_header(patchRes.headers, 'x-staged-offline') ??
                  _header(patchRes.headers, 'x-hub-staged') ??
                  '')
              .toLowerCase() ==
          'true') {
        stagedOffline = true;
      }
      offset = _parseHeaderInt(
        _header(patchRes.headers, 'upload-offset'),
        fallback: end,
      );

      yield TusUploadProgress(
        uploadId: uploadId,
        filename: filename,
        bytesUploaded: offset,
        totalBytes: totalBytes,
        completed: offset >= totalBytes,
        stagedOffline: stagedOffline,
      );
    }
  }

  /// `HEAD /v1/proxy/{node_id}/tus/{upload_id}` returning server-acknowledged byte offset.
  Future<int> queryUploadOffset({
    required String nodeId,
    required String uploadId,
  }) async {
    final String encodedNode = Uri.encodeComponent(nodeId);
    final String encodedUpload = Uri.encodeComponent(uploadId);
    final http.Response headRes = await _http.head(
      _endpoint('/v1/proxy/$encodedNode/tus/$encodedUpload'),
      headers: _authHeaders(<String, String>{
        'Tus-Resumable': kTusResumableVersion,
      }),
    );
    if (headRes.statusCode < 200 || headRes.statusCode >= 300) {
      throw ControlPlaneHttpException(headRes.statusCode, headRes.body);
    }
    return _parseHeaderInt(_header(headRes.headers, 'upload-offset'), fallback: 0);
  }

  /// Downloads a file from `GET /v1/proxy/{node_id}/files/{filename}` using HTTP
  /// `Range: bytes=start-end` requests (supporting both `206 Partial Content` and `200 OK`).
  Future<Uint8List> downloadFile({
    required String nodeId,
    required String filename,
    int chunkSize = kDefaultTusChunkSizeBytes,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final String encodedNode = Uri.encodeComponent(nodeId);
    final String encodedFile = Uri.encodeComponent(filename);
    final Uri uri = _endpoint('/v1/proxy/$encodedNode/files/$encodedFile');

    final BytesBuilder builder = BytesBuilder(copy: false);
    int offset = 0;
    int? totalSize;
    final int effectiveChunk = math.max(1, chunkSize);

    while (totalSize == null || offset < totalSize) {
      final int end = offset + effectiveChunk - 1;
      final http.Response res = await _http.get(
        uri,
        headers: _authHeaders(<String, String>{
          'Range': 'bytes=$offset-$end',
        }),
      );

      if (res.statusCode == 200) {
        builder.add(res.bodyBytes);
        totalSize = res.bodyBytes.length;
        offset = totalSize;
        onProgress?.call(offset, totalSize);
        break;
      }

      if (res.statusCode == 206) {
        builder.add(res.bodyBytes);
        offset += res.bodyBytes.length;
        totalSize ??= _parseTotalFromContentRange(
          _header(res.headers, 'content-range'),
        );
        final int reportedTotal = totalSize ?? offset;
        onProgress?.call(offset, reportedTotal);
        if (res.bodyBytes.isEmpty) {
          break;
        }
        continue;
      }

      throw ControlPlaneHttpException(res.statusCode, res.body);
    }

    return builder.takeBytes();
  }

  String? _header(Map<String, String> headers, String name) {
    final String? direct = headers[name];
    if (direct != null) {
      return direct;
    }
    final String lower = name.toLowerCase();
    for (final MapEntry<String, String> entry in headers.entries) {
      if (entry.key.toLowerCase() == lower) {
        return entry.value;
      }
    }
    return null;
  }

  String _extractUploadId(http.Response res) {
    final String location = (_header(res.headers, 'location') ?? '').trim();
    if (location.isNotEmpty) {
      final Uri uri = Uri.parse(location);
      if (uri.pathSegments.isNotEmpty) {
        final String last = uri.pathSegments.last.trim();
        if (last.isNotEmpty) {
          return last;
        }
      }
    }
    if (res.body.trim().isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(res.body);
        if (decoded is Map<dynamic, dynamic> && decoded['upload_id'] != null) {
          return decoded['upload_id'].toString();
        }
      } catch (_) {
        // Ignore non-JSON body.
      }
    }
    throw const FormatException('Missing upload_id / Location in tus response');
  }

  int _parseHeaderInt(String? value, {int fallback = 0}) {
    if (value == null) return fallback;
    return int.tryParse(value.trim()) ?? fallback;
  }

  int? _parseTotalFromContentRange(String? contentRange) {
    if (contentRange == null || !contentRange.contains('/')) {
      return null;
    }
    final String totalPart = contentRange.split('/').last.trim();
    return int.tryParse(totalPart);
  }

  void close() {
    if (_ownsClient) {
      _http.close();
    }
  }
}

/// Strict `account_id`-scoped Clipboard bridge.
///
/// NEVER broadcasts to multiple nodes; rejects blank or `*` account identifiers.
class ScopedClipboardHelper {
  ScopedClipboardHelper({
    required this.muxClient,
    Future<String?> Function()? readSystemClipboard,
    Future<void> Function(String text)? writeSystemClipboard,
  })  : _readSystemClipboard = readSystemClipboard ?? _defaultReadClipboard,
        _writeSystemClipboard = writeSystemClipboard ?? _defaultWriteClipboard;

  final MuxWsClient muxClient;
  final Future<String?> Function() _readSystemClipboard;
  final Future<void> Function(String text) _writeSystemClipboard;

  static Future<String?> _defaultReadClipboard() async {
    final ClipboardData? data = await Clipboard.getData(Clipboard.kTextPlain);
    return data?.text;
  }

  static Future<void> _defaultWriteClipboard(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
  }

  /// Pushes local phone clipboard text strictly to [accountId] / [nodeId].
  Future<String> pushPhoneClipboardToNode({
    required String accountId,
    required String nodeId,
    String? overrideText,
  }) async {
    _validateScope(accountId);
    final String text = overrideText ?? (await _readSystemClipboard()) ?? '';
    muxClient.pushClipboard(
      accountId: accountId,
      nodeId: nodeId,
      text: text,
    );
    return text;
  }

  /// Requests clipboard pull strictly from [accountId] / [nodeId].
  void requestPullFromNode({
    required String accountId,
    required String nodeId,
  }) {
    _validateScope(accountId);
    muxClient.pullClipboard(
      accountId: accountId,
      nodeId: nodeId,
    );
  }

  /// Writes text received from `clipboard.data` into the phone's local clipboard.
  Future<void> applyPulledClipboardToPhone({
    required String accountId,
    required String text,
  }) async {
    _validateScope(accountId);
    await _writeSystemClipboard(text);
  }

  static void _validateScope(String accountId) {
    final String cleaned = accountId.trim();
    if (cleaned.isEmpty || cleaned == '*') {
      throw ArgumentError.value(
        accountId,
        'accountId',
        'Scoped clipboard refuses empty or wildcard (*) account_id',
      );
    }
  }
}
