import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_zalo/flutter_zalo.dart';

/// Adapter that returns a fixed HTTP status + body for every request.
class _StatusAdapter implements HttpClientAdapter {
  _StatusAdapter(this.status, {this.body = '{}'});
  final int status;
  final String body;
  @override
  void close({bool force = false}) {}
  @override
  Future<ResponseBody> fetch(
    RequestOptions o,
    Stream<Uint8List>? s,
    Future<void>? c,
  ) async {
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

// Valid base64 for a 16-byte AES key so encodeZaloPayload() does not throw
// before the request reaches the HTTP layer.
const _validSecretKey = 'AAAAAAAAAAAAAAAAAAAAAA==';

ZaloConnectionSnapshot _snapshot() => ZaloConnectionSnapshot(
      credentials: const ZaloCredentials(cookie: 'c', imei: 'i', userAgent: 'ua'),
      profile: const ZaloProfile(displayName: 'T', avatarUrl: ''),
      session: ZaloSessionInfo(
        userId: 'uid-1',
        secretKey: _validSecretKey,
        serviceMap: const {
          'group': ['https://group.example.test'],
          'profile': ['https://profile.example.test'],
        },
        wsUrls: const ['wss://ws.example.test/'],
        settings: const {},
        extraVersions: const {},
      ),
    );

/// Adapter that records the query of every request, then answers 200 `{}`.
class _CaptureAdapter extends _StatusAdapter {
  _CaptureAdapter() : super(200);
  final List<Map<String, dynamic>> queries = [];
  @override
  Future<ResponseBody> fetch(
    RequestOptions o,
    Stream<Uint8List>? s,
    Future<void>? c,
  ) {
    queries.add(Map<String, dynamic>.from(o.uri.queryParameters));
    return super.fetch(o, s, c);
  }
}

void main() {
  test('requests carry zpw_ver=695', () async {
    final adapter = _CaptureAdapter();
    final dio = Dio(BaseOptions(validateStatus: (_) => true))
      ..httpClientAdapter = adapter;
    final client = ZaloDartClient.fromSnapshot(_snapshot(), client: dio);

    try {
      await client.fetchGroupInfoBatch(['123']);
    } catch (_) {}

    expect(adapter.queries, isNotEmpty);
    expect(adapter.queries.first['zpw_ver'], '695');
  });

  test(
    'HTTP 401 on fetchGroupInfoBatch does NOT invalidate the session',
    () async {
      ZaloSessionEndReason? captured;
      final dio = Dio(BaseOptions(validateStatus: (_) => true))
        ..httpClientAdapter = _StatusAdapter(401);
      final client = ZaloDartClient.fromSnapshot(
        _snapshot(),
        client: dio,
        onSessionInvalidated: (reason) async => captured = reason,
      );

      await expectLater(
        client.fetchGroupInfoBatch(['123']),
        throwsA(isA<Exception>()),
      );
      // Give the fire-and-forget invalidation chain time to settle if it were
      // (incorrectly) triggered.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(captured, isNull);
    },
  );

  test(
    'HTTP 401 on fetchUserInfoBatch does NOT invalidate the session',
    () async {
      ZaloSessionEndReason? captured;
      final dio = Dio(BaseOptions(validateStatus: (_) => true))
        ..httpClientAdapter = _StatusAdapter(401);
      final client = ZaloDartClient.fromSnapshot(
        _snapshot(),
        client: dio,
        onSessionInvalidated: (reason) async => captured = reason,
      );

      await expectLater(
        client.fetchUserInfoBatch(['123']),
        throwsA(isA<Exception>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(captured, isNull);
    },
  );

  test(
    'HTTP 200 duplicate-connection error_code on fetchGroupInfoBatch does '
    'NOT invalidate the session',
    () async {
      ZaloSessionEndReason? captured;
      // getmg-v2 can return HTTP 200 with a body error_code that maps to a
      // session-invalidation code (3000 = duplicate connection). A best-effort
      // thread-info fetch must NOT tear down the realtime session over it.
      final dio = Dio(BaseOptions(validateStatus: (_) => true))
        ..httpClientAdapter = _StatusAdapter(
          200,
          body: '{"error_code":3000,"error_message":"duplicate"}',
        );
      final client = ZaloDartClient.fromSnapshot(
        _snapshot(),
        client: dio,
        onSessionInvalidated: (reason) async => captured = reason,
      );

      await expectLater(
        client.fetchGroupInfoBatch(['123']),
        throwsA(isA<Exception>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(captured, isNull);
    },
  );

  test(
    'HTTP 200 duplicate-connection error_code on fetchUserInfoBatch does '
    'NOT invalidate the session',
    () async {
      ZaloSessionEndReason? captured;
      final dio = Dio(BaseOptions(validateStatus: (_) => true))
        ..httpClientAdapter = _StatusAdapter(
          200,
          body: '{"error_code":3000,"error_message":"duplicate"}',
        );
      final client = ZaloDartClient.fromSnapshot(
        _snapshot(),
        client: dio,
        onSessionInvalidated: (reason) async => captured = reason,
      );

      await expectLater(
        client.fetchUserInfoBatch(['123']),
        throwsA(isA<Exception>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(captured, isNull);
    },
  );
}
