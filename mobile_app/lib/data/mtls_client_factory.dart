import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'mux_ws_client.dart';

/// Bundle holding matching HTTP and WebSocket transports configured with an
/// optional PKCS#12 (`.p12` / `.pfx`) client mTLS certificate.
class MtlsTransportBundle {
  const MtlsTransportBundle({
    required this.httpClient,
    required this.wsChannelFactory,
    required this.mtlsActive,
    this.errorMessage,
  });

  final http.Client httpClient;
  final WebSocketChannelFactory wsChannelFactory;
  final bool mtlsActive;
  final String? errorMessage;
}

/// Builds `http.Client` (`IOClient(HttpClient(context: secCtx))`) and
/// `WebSocketChannelFactory` (`IOWebSocketChannel.connect(..., customClient: ...)`)
/// backed by a `dart:io` [SecurityContext] loaded with a `.p12` client bundle.
///
/// Cleanly falls back to default `http.Client()` and `WebSocketChannel.connect`
/// when mTLS is disabled, `.p12` path is empty, running on Web, or inside widget tests.
class MtlsClientFactory {
  const MtlsClientFactory._();

  static SecurityContext? tryLoadPkcs12Context({
    required String p12Path,
    String password = '',
  }) {
    if (kIsWeb) {
      return null;
    }
    final String trimmedPath = p12Path.trim();
    if (trimmedPath.isEmpty) {
      return null;
    }
    final File certFile = File(trimmedPath);
    if (!certFile.existsSync()) {
      throw FileSystemException('未找到 .p12 客户端证书文件', trimmedPath);
    }
    final List<int> p12Bytes = certFile.readAsBytesSync();
    final SecurityContext secCtx = SecurityContext(withTrustedRoots: true);
    final String? effectivePassword = password.isEmpty ? null : password;
    secCtx.useCertificateChainBytes(p12Bytes, password: effectivePassword);
    secCtx.usePrivateKeyBytes(p12Bytes, password: effectivePassword);
    return secCtx;
  }

  static MtlsTransportBundle create({
    required bool mtlsEnabled,
    required String clientP12Path,
    String clientP12Password = '',
  }) {
    final String trimmedPath = clientP12Path.trim();
    if (!mtlsEnabled || trimmedPath.isEmpty || kIsWeb) {
      return MtlsTransportBundle(
        httpClient: http.Client(),
        wsChannelFactory: WebSocketChannel.connect,
        mtlsActive: false,
      );
    }

    try {
      final SecurityContext? secCtx = tryLoadPkcs12Context(
        p12Path: trimmedPath,
        password: clientP12Password,
      );
      if (secCtx == null) {
        return MtlsTransportBundle(
          httpClient: http.Client(),
          wsChannelFactory: WebSocketChannel.connect,
          mtlsActive: false,
        );
      }

      final HttpClient ioHttp = HttpClient(context: secCtx);
      final http.Client client = IOClient(ioHttp);
      WebSocketChannel channelFactory(Uri uri) {
        final HttpClient wsHttpClient = HttpClient(context: secCtx);
        return IOWebSocketChannel.connect(uri, customClient: wsHttpClient);
      }

      return MtlsTransportBundle(
        httpClient: client,
        wsChannelFactory: channelFactory,
        mtlsActive: true,
      );
    } catch (error) {
      debugPrint('MtlsClientFactory fallback to standard TLS: $error');
      return MtlsTransportBundle(
        httpClient: http.Client(),
        wsChannelFactory: WebSocketChannel.connect,
        mtlsActive: false,
        errorMessage: error.toString(),
      );
    }
  }
}
