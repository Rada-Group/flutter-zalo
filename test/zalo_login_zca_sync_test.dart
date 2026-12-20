import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_zalo/flutter_zalo.dart';

// Tests for the zca-js Nov 2026 login sync: 1a718e1 (QR login) and 7d514b9
// (session bootstrap). Only fake HTTP adapters, never real Zalo endpoints.

class _Recorded {
  _Recorded(this.path, this.query, this.form, this.headers);
  final String path;
  final Map<String, String> query;
  final Map<String, String> form;
  final Map<String, dynamic> headers;
}

ResponseBody _json(Map<String, dynamic> body, {int status = 200}) =>
    ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );

ResponseBody _html(String body) => ResponseBody.fromString(
  body,
  200,
  headers: {
    Headers.contentTypeHeader: ['text/html'],
  },
);

String _png(List<int> bytes) => 'data:image/png;base64,${base64Encode(bytes)}';

/// Fake QR login server. [scanScript] / [confirmScript] answer successive polls;
/// when exhausted, [onScan] / [onConfirm] answer subsequent polls.
class _QrAdapter implements HttpClientAdapter {
  _QrAdapter({
    List<FutureOr<ResponseBody> Function()>? scan,
    List<FutureOr<ResponseBody> Function()>? confirm,
    this.onScan,
    this.onConfirm,
    this.onConfirmWithCode,
  }) : scanScript = scan ?? [],
       confirmScript = confirm ?? [];

  final List<FutureOr<ResponseBody> Function()> scanScript;
  final List<FutureOr<ResponseBody> Function()> confirmScript;
  final FutureOr<ResponseBody> Function(String code)? onScan;
  final FutureOr<ResponseBody> Function()? onConfirm;
  final FutureOr<ResponseBody> Function(String code)? onConfirmWithCode;
  final List<_Recorded> requests = [];
  final List<String> checkSessionUrls = [];
  int _generateCount = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    final form = options.data is Map
        ? Map<String, String>.from(options.data as Map)
        : <String, String>{};
    requests.add(
      _Recorded(
        path,
        options.uri.queryParameters,
        form,
        Map<String, dynamic>.from(options.headers),
      ),
    );
    switch (path) {
      case '/account':
        return _html(
          '<script src="https://stc-zlogin.zdn.vn/main-1.0.0.js"></script>',
        );
      case '/account/logininfo':
      case '/account/verify-client':
        return _json(const {'error_code': 0});
      case '/account/checksession':
        checkSessionUrls.add(options.uri.toString());
        return _json(const {'error_code': 0});
      case '/account/authen/qr/generate':
        _generateCount += 1;
        final code = _generateCount == 1
            ? 'qr-code-1'
            : 'qr-code-r${_generateCount - 1}';
        final imageBytes = _generateCount == 1
            ? const [1, 2, 3]
            : [1, 2, 3, _generateCount];
        return _json({
          'data': {'code': code, 'image': _png(imageBytes)},
        });
      case '/account/authen/qr/waiting-scan':
        if (scanScript.isNotEmpty) {
          return await scanScript.removeAt(0)();
        }
        if (onScan != null) {
          return await onScan!(form['code'] ?? '');
        }
        throw StateError('Unexpected waiting-scan call');
      case '/account/authen/qr/waiting-confirm':
        if (onConfirmWithCode != null) {
          return await onConfirmWithCode!(form['code'] ?? '');
        }
        if (confirmScript.isNotEmpty) {
          return await confirmScript.removeAt(0)();
        }
        if (onConfirm != null) {
          return await onConfirm!();
        }
        throw StateError('Unexpected waiting-confirm call');
      case '/jr/userinfo':
        return _json({
          'error_code': 0,
          'data': {
            'logged': true,
            'session_chat_valid': true,
            'info': {'name': 'Test User', 'avatar': ''},
          },
        });
    }
    throw StateError('Unexpected request: ${options.uri}');
  }

  List<_Recorded> to(String path) =>
      requests.where((r) => r.path == path).toList();
}

ResponseBody _scanOk() => _json({
  'error_code': 0,
  'data': {'display_name': 'Tài xế A', 'avatar': ''},
});

ResponseBody _confirmOk() => _json(const {'error_code': 0});

ZaloQrLoginService _service(
  _QrAdapter adapter, {
  Duration? qrExpiresAfter,
  int? maxQrAutoRefreshes,
}) {
  final dio = Dio(
    BaseOptions(responseType: ResponseType.plain, validateStatus: (_) => true),
  )..httpClientAdapter = adapter;
  if (qrExpiresAfter != null && maxQrAutoRefreshes != null) {
    return ZaloQrLoginService(
      client: dio,
      qrExpiresAfter: qrExpiresAfter,
      maxQrAutoRefreshes: maxQrAutoRefreshes,
    );
  }
  if (qrExpiresAfter != null) {
    return ZaloQrLoginService(client: dio, qrExpiresAfter: qrExpiresAfter);
  }
  if (maxQrAutoRefreshes != null) {
    return ZaloQrLoginService(
      client: dio,
      maxQrAutoRefreshes: maxQrAutoRefreshes,
    );
  }
  return ZaloQrLoginService(client: dio);
}

// ---------------------------------------------------------------------------
// Session bootstrap (7d514b9)
// ---------------------------------------------------------------------------

const _imei = 'imei-test';
const _firstLaunch = 1700000000000;
// 16 zero bytes -> valid AES key for encodeZaloPayload.
const _secretKey = 'AAAAAAAAAAAAAAAAAAAAAA==';

class _SessionAdapter implements HttpClientAdapter {
  _SessionAdapter({this.preSessionFails = false, this.drConfig});

  final bool preSessionFails;
  final Map<String, dynamic>? drConfig;
  final List<_Recorded> requests = [];
  int serverInfoCalls = 0;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add(
      _Recorded(
        path,
        options.uri.queryParameters,
        const {},
        Map<String, dynamic>.from(options.headers),
      ),
    );
    if (path == '/api/login/getServerInfo') {
      serverInfoCalls += 1;
      if (serverInfoCalls == 1 && preSessionFails) {
        return _json(const {'error_code': 1}, status: 500);
      }
      return _json({
        'data': {
          'setttings': {
            'features': {if (drConfig != null) 'dr_config': drConfig},
          },
          'extra_ver': {},
        },
      });
    }
    if (path == '/api/login/getLoginInfo') {
      final encryptor = ZaloLoginParamsEncryptor(
        type: 30,
        imei: _imei,
        firstLaunchTime: _firstLaunch,
        randomStringBuilder: (_, _) => 'fixedext',
      );
      return _json({
        'data': encryptor.encodeData(
          jsonEncode({
            'data': {
              'uid': 'uid-1',
              'zpw_enk': _secretKey,
              'zpw_service_map_v3': {
                'profile': ['https://profile.example.test'],
              },
              'zpw_ws': ['wss://ws.example.test/'],
            },
          }),
        ),
      });
    }
    if (path == '/api/social/profile/me-v2') {
      return _json({
        'data': encodeZaloPayload(
          _secretKey,
          jsonEncode({
            'data': {
              'profile': {'displayName': 'Tài xế A'},
            },
          }),
        ),
      });
    }
    throw StateError('Unexpected request: ${options.uri}');
  }
}

ZaloDartClient _sessionClient(_SessionAdapter adapter, {String? viewerKey}) {
  final dio = Dio(BaseOptions(validateStatus: (_) => true))
    ..httpClientAdapter = adapter;
  return ZaloDartClient(
    credentials: const ZaloCredentials(
      cookie: 'c',
      imei: _imei,
      userAgent: 'ua',
    ),
    client: dio,
    firstLaunchTime: _firstLaunch,
    randomStringBuilder: (_, _) => 'fixedext',
    viewerKey: viewerKey,
  );
}

void main() {
  group('QR login (zca-js 1a718e1)', () {
    test(
      'generate omits cliGenQR and uses continue=zalo.me/pc; logininfo uses zalo.me/pc',
      () async {
        final adapter = _QrAdapter(scan: [_scanOk], confirm: [_confirmOk]);
        await _service(adapter).startLogin().drain<void>();

        final generate = adapter.to('/account/authen/qr/generate').single;
        expect(generate.form.containsKey('cliGenQR'), isFalse);
        expect(generate.form['continue'], 'https://zalo.me/pc');
        final info = adapter.to('/account/logininfo').single;
        expect(info.form['continue'], 'https://zalo.me/pc');
        expect(
          generate.headers['Referer'],
          'https://id.zalo.me/account?continue=https%3A%2F%2Fchat.zalo.me%2F',
        );
      },
    );

    test(
      'verify-client is sent once with type=device and continue=zalo.me/pc, between logininfo and generate',
      () async {
        final adapter = _QrAdapter(scan: [_scanOk], confirm: [_confirmOk]);
        await _service(adapter).startLogin().drain<void>();

        final verifyCalls = adapter.to('/account/verify-client');
        expect(verifyCalls, hasLength(1));
        final verify = verifyCalls.single;
        expect(verify.form['type'], 'device');
        expect(verify.form['continue'], 'https://zalo.me/pc');
        expect(verify.form['v'], '1.0.0');

        final paths = adapter.requests.map((r) => r.path).toList();
        final loginInfoIdx = paths.indexOf('/account/logininfo');
        final verifyIdx = paths.indexOf('/account/verify-client');
        final generateIdx = paths.indexOf('/account/authen/qr/generate');
        expect(loginInfoIdx, greaterThanOrEqualTo(0));
        expect(verifyIdx, greaterThan(loginInfoIdx));
        expect(generateIdx, greaterThan(verifyIdx));
      },
    );

    test(
      'expired QR while waiting for scan is regenerated and the new code is polled and confirmed',
      () async {
        var firstQrWaits = 0;
        final adapter = _QrAdapter(
          onScan: (code) async {
            if (code == 'qr-code-1') {
              firstQrWaits += 1;
              if (firstQrWaits >= 2) {
                await Future<void>.delayed(const Duration(milliseconds: 60));
              }
              return _json(const {'error_code': 8});
            }
            return _scanOk();
          },
          onConfirmWithCode: (code) {
            if (code == 'qr-code-1') {
              return _json(const {'error_code': 8});
            }
            return _confirmOk();
          },
        );
        final events = <ZaloQrLoginEvent>[];
        await _service(
          adapter,
          qrExpiresAfter: const Duration(milliseconds: 50),
        ).startLogin().forEach(events.add);

        final qrEvents = events
            .where((e) => e.type == ZaloQrLoginEventType.qrGenerated)
            .toList();
        expect(qrEvents, hasLength(2));
        expect(qrEvents[0].qrCode, 'qr-code-1');
        expect(qrEvents[1].qrCode, 'qr-code-r1');
        expect(qrEvents[1].qrImageBytes, Uint8List.fromList([1, 2, 3, 2]));

        expect(adapter.to('/account'), hasLength(1));
        expect(adapter.to('/account/logininfo'), hasLength(1));
        expect(adapter.to('/account/verify-client'), hasLength(1));
        expect(adapter.to('/account/authen/qr/generate'), hasLength(2));
        expect(
          adapter.to('/account/authen/qr/waiting-scan').last.form['code'],
          'qr-code-r1',
        );
        expect(
          adapter
              .to('/account/authen/qr/waiting-confirm')
              .map((r) => r.form['code']),
          ['qr-code-1', 'qr-code-r1'],
        );
        expect(
          adapter.to('/account/authen/qr/waiting-confirm').last.form['code'],
          'qr-code-r1',
        );
        expect(events.last.type, ZaloQrLoginEventType.success);
      },
    );

    test(
      'gives up with ZaloQrExpiredException after maxQrAutoRefreshes',
      () async {
        final adapter = _QrAdapter(
          onScan: (_) async {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return _json(const {'error_code': 8});
          },
          onConfirmWithCode: (code) {
            if (code == 'qr-code-1' || code == 'qr-code-r1') {
              return _json(const {'error_code': 8});
            }
            throw StateError('Unexpected waiting-confirm for $code');
          },
        );
        await expectLater(
          _service(
            adapter,
            qrExpiresAfter: const Duration(milliseconds: 10),
            maxQrAutoRefreshes: 1,
          ).startLogin().drain<void>(),
          throwsA(isA<ZaloQrExpiredException>()),
        );

        expect(adapter.to('/account/authen/qr/generate'), hasLength(2));
      },
    );

    test('expiry while waiting for confirm does not regenerate', () async {
      final adapter = _QrAdapter(
        scan: [_scanOk],
        onConfirm: () async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return _json(const {'error_code': 8});
        },
      );
      await expectLater(
        _service(
          adapter,
          qrExpiresAfter: const Duration(milliseconds: 10),
          maxQrAutoRefreshes: 3,
        ).startLogin().drain<void>(),
        throwsA(isA<ZaloQrExpiredException>()),
      );

      expect(adapter.to('/account/authen/qr/generate'), hasLength(1));
    });

    test(
      'status 4 after auto-refresh still confirms with the latest generated code',
      () async {
        final adapter = _QrAdapter(
          onScan: (code) async {
            if (code == 'qr-code-1') {
              await Future<void>.delayed(const Duration(milliseconds: 20));
              return _json(const {'error_code': 8});
            }
            if (code == 'qr-code-r1') {
              return _json({
                'error_code': 0,
                'data': {
                  'status': 4,
                  'code': 'qr-code-rot',
                  'token': 'tok-rot',
                  'image': _png([7, 7]),
                },
              });
            }
            return _scanOk();
          },
          onConfirmWithCode: (code) {
            if (code == 'qr-code-1') {
              return _json(const {'error_code': 8});
            }
            return _confirmOk();
          },
        );
        final events = <ZaloQrLoginEvent>[];
        await _service(
          adapter,
          qrExpiresAfter: const Duration(milliseconds: 10),
          maxQrAutoRefreshes: 2,
        ).startLogin().forEach(events.add);

        expect(adapter.to('/account/authen/qr/generate'), hasLength(2));
        expect(
          adapter
              .to('/account/authen/qr/waiting-scan')
              .map((r) => r.form['code']),
          ['qr-code-1', 'qr-code-r1', 'qr-code-rot'],
        );
        expect(
          adapter
              .to('/account/authen/qr/waiting-confirm')
              .map((r) => r.form['code']),
          ['qr-code-1', 'qr-code-r1'],
        );
        expect(
          adapter.to('/account/authen/qr/waiting-confirm').last.form['code'],
          'qr-code-r1',
        );
        expect(events.last.type, ZaloQrLoginEventType.success);
      },
    );

    test('status 4 does not reset maxQrAutoRefreshes', () async {
      final adapter = _QrAdapter(
        onScan: (code) async {
          if (code == 'qr-code-1') {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            return _json(const {'error_code': 8});
          }
          if (code == 'qr-code-r1') {
            return _json({
              'error_code': 0,
              'data': {
                'status': 4,
                'code': 'qr-code-rot',
                'token': 'tok-rot',
                'image': _png([8, 8]),
              },
            });
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return _json(const {'error_code': 8});
        },
        onConfirmWithCode: (code) {
          if (code == 'qr-code-1' || code == 'qr-code-r1') {
            return _json(const {'error_code': 8});
          }
          throw StateError('Unexpected waiting-confirm for $code');
        },
      );
      await expectLater(
        _service(
          adapter,
          qrExpiresAfter: const Duration(milliseconds: 10),
          maxQrAutoRefreshes: 1,
        ).startLogin().drain<void>(),
        throwsA(isA<ZaloQrExpiredException>()),
      );

      expect(adapter.to('/account/authen/qr/generate'), hasLength(2));
      expect(
        adapter
            .to('/account/authen/qr/waiting-scan')
            .map((r) => r.form['code']),
        ['qr-code-1', 'qr-code-r1', 'qr-code-rot'],
      );
    });

    test(
      'waiting-scan status 4 switches to the new code and surfaces the new image',
      () async {
        final adapter = _QrAdapter(
          scan: [
            () => _json({
              'error_code': 0,
              'data': {
                'status': 4,
                'code': 'qr-code-2',
                'token': 'tok-2',
                'image': _png([9, 9]),
              },
            }),
            _scanOk,
          ],
          confirm: [_confirmOk],
        );
        final events = <ZaloQrLoginEvent>[];
        await _service(adapter).startLogin().forEach(events.add);

        final qrEvents = events
            .where((e) => e.type == ZaloQrLoginEventType.qrGenerated)
            .toList();
        expect(qrEvents, hasLength(2));
        expect(qrEvents[0].qrCode, 'qr-code-1');
        expect(qrEvents[1].qrCode, 'qr-code-2');
        expect(qrEvents[1].qrImageBytes, Uint8List.fromList([9, 9]));

        final scans = adapter.to('/account/authen/qr/waiting-scan');
        expect(scans.map((r) => r.form['code']), ['qr-code-1', 'qr-code-2']);
        // confirm uses the ORIGINAL generate code
        expect(
          adapter.to('/account/authen/qr/waiting-confirm').single.form['code'],
          'qr-code-1',
        );
        expect(events.last.type, ZaloQrLoginEventType.success);
      },
    );

    test(
      'waiting-scan status 4 without a new code or image fails the login',
      () async {
        final adapter = _QrAdapter(
          scan: [
            () => _json({
              'error_code': 0,
              'data': {'status': 4},
            }),
          ],
        );
        await expectLater(
          _service(adapter).startLogin().drain<void>(),
          throwsA(isA<ZaloLoginException>()),
        );
      },
    );

    test('waiting-scan status 5 fails the login', () async {
      final adapter = _QrAdapter(
        scan: [
          () => _json({
            'error_code': 0,
            'data': {'status': 5},
          }),
        ],
      );
      await expectLater(
        _service(adapter).startLogin().drain<void>(),
        throwsA(isA<ZaloLoginException>()),
      );
      expect(adapter.to('/account/authen/qr/waiting-confirm'), isEmpty);
    });

    test('waiting-scan HTTP 502/504 keeps polling like error_code 8', () async {
      final adapter = _QrAdapter(
        scan: [
          () => ResponseBody.fromString('<html>Bad gateway</html>', 502),
          () => ResponseBody.fromString('', 504),
          _scanOk,
        ],
        confirm: [_confirmOk],
      );
      final events = <ZaloQrLoginEvent>[];
      await _service(adapter).startLogin().forEach(events.add);

      expect(adapter.to('/account/authen/qr/waiting-scan'), hasLength(3));
      expect(events.last.type, ZaloQrLoginEventType.success);
    });

    test(
      'waiting-confirm HTTP 502/504 keeps polling like error_code 8',
      () async {
        final adapter = _QrAdapter(
          scan: [_scanOk],
          confirm: [
            () => ResponseBody.fromString('', 504),
            () => ResponseBody.fromString('', 502),
            _confirmOk,
          ],
        );
        final events = <ZaloQrLoginEvent>[];
        await _service(adapter).startLogin().forEach(events.add);

        expect(adapter.to('/account/authen/qr/waiting-confirm'), hasLength(3));
        expect(events.last.type, ZaloQrLoginEventType.success);
      },
    );

    test('waiting-confirm body has no gToken/gAction', () async {
      final adapter = _QrAdapter(scan: [_scanOk], confirm: [_confirmOk]);
      await _service(adapter).startLogin().drain<void>();

      final confirm = adapter.to('/account/authen/qr/waiting-confirm').single;
      expect(confirm.form.containsKey('gToken'), isFalse);
      expect(confirm.form.containsKey('gAction'), isFalse);
      expect(confirm.form['continue'], 'https://chat.zalo.me/');
    });

    test('waiting-confirm data.url is used for checksession', () async {
      final adapter = _QrAdapter(
        scan: [_scanOk],
        confirm: [
          () => _json({
            'error_code': 0,
            'data': {'url': 'https://id.zalo.me/account/checksession?x=1'},
          }),
        ],
      );
      await _service(adapter).startLogin().drain<void>();

      expect(adapter.checkSessionUrls, [
        'https://id.zalo.me/account/checksession?x=1',
      ]);
    });

    test('waiting-confirm data.url on a foreign host is ignored', () async {
      final adapter = _QrAdapter(
        scan: [_scanOk],
        confirm: [
          () => _json({
            'error_code': 0,
            'data': {'url': 'https://evil.example.com/account/checksession'},
          }),
        ],
      );
      await _service(adapter).startLogin().drain<void>();

      expect(adapter.checkSessionUrls, hasLength(1));
      expect(Uri.parse(adapter.checkSessionUrls.single).host, 'id.zalo.me');
    });

    test(
      'waiting-confirm error_code -14 throws ZaloQrExpiredException',
      () async {
        final adapter = _QrAdapter(
          scan: [_scanOk],
          confirm: [
            () => _json(const {'error_code': -14}),
          ],
        );
        await expectLater(
          _service(adapter).startLogin().drain<void>(),
          throwsA(isA<ZaloQrExpiredException>()),
        );
      },
    );
  });

  group('session bootstrap (zca-js 7d514b9)', () {
    test(
      'pre-session getServerInfo sends sp_mtn=-1, bkt=-1, viewerKey and a signkey over all params',
      () async {
        final adapter = _SessionAdapter();
        await _sessionClient(adapter, viewerKey: 'vk-1').initSession();

        final calls = adapter.requests
            .where((r) => r.path == '/api/login/getServerInfo')
            .toList();
        expect(calls, hasLength(2));
        final pre = calls.first.query;
        expect(pre['sp_mtn'], '-1');
        expect(pre['bkt'], '-1');
        expect(pre['viewerKey'], 'vk-1');
        expect(pre.containsKey('floatMenuPos'), isFalse);
        final signed = Map<String, dynamic>.from(pre)..remove('signkey');
        expect(pre['signkey'], buildZaloSignKey('getserverinfo', signed));
        expect(
          signed.keys,
          containsAll([
            'imei',
            'type',
            'client_version',
            'computer_name',
            'sp_mtn',
            'bkt',
            'viewerKey',
          ]),
        );
      },
    );

    test('pre-session call omits viewerKey when none is configured', () async {
      final adapter = _SessionAdapter();
      await _sessionClient(adapter).initSession();

      final pre = adapter.requests
          .firstWhere((r) => r.path == '/api/login/getServerInfo')
          .query;
      expect(pre.containsKey('viewerKey'), isFalse);
    });

    test(
      'post-login getServerInfo carries dr_config values and floatMenuPos=null, signed over all params',
      () async {
        final adapter = _SessionAdapter(
          drConfig: {'supportMaintenance': 1, 'bucketId': 7},
        );
        await _sessionClient(adapter, viewerKey: 'vk-1').initSession();

        final post = adapter.requests
            .where((r) => r.path == '/api/login/getServerInfo')
            .last
            .query;
        expect(post['sp_mtn'], '1');
        expect(post['bkt'], '7');
        expect(post['floatMenuPos'], 'null');
        expect(post.containsKey('viewerKey'), isFalse);
        final signed = Map<String, dynamic>.from(post)..remove('signkey');
        expect(post['signkey'], buildZaloSignKey('getserverinfo', signed));
      },
    );

    test(
      'post-login call falls back to -1/-1 when dr_config is missing',
      () async {
        final adapter = _SessionAdapter();
        await _sessionClient(adapter).initSession();

        final post = adapter.requests
            .where((r) => r.path == '/api/login/getServerInfo')
            .last
            .query;
        expect(post['sp_mtn'], '-1');
        expect(post['bkt'], '-1');
        expect(post['floatMenuPos'], 'null');
      },
    );

    test(
      'pre-session failure is only a warning and does not fail login',
      () async {
        final adapter = _SessionAdapter(preSessionFails: true);
        final profile = await _sessionClient(adapter).initSession();

        expect(profile.displayName, 'Tài xế A');
        expect(adapter.serverInfoCalls, 2);
      },
    );
  });
}
