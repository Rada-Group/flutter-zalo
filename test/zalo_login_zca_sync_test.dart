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

/// Fake QR login server. [scanScript] / [confirmScript] answer successive polls.
class _QrAdapter implements HttpClientAdapter {
  _QrAdapter({
    List<ResponseBody Function()>? scan,
    List<ResponseBody Function()>? confirm,
  }) : scanScript = scan ?? [],
       confirmScript = confirm ?? [];

  final List<ResponseBody Function()> scanScript;
  final List<ResponseBody Function()> confirmScript;
  final List<_Recorded> requests = [];
  final List<String> checkSessionUrls = [];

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
        return _json(const {'error_code': 0});
      case '/account/checksession':
        checkSessionUrls.add(options.uri.toString());
        return _json(const {'error_code': 0});
      case '/account/authen/qr/generate':
        return _json({
          'data': {
            'code': 'qr-code-1',
            'image': _png([1, 2, 3]),
          },
        });
      case '/account/authen/qr/waiting-scan':
        return scanScript.removeAt(0)();
      case '/account/authen/qr/waiting-confirm':
        return confirmScript.removeAt(0)();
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

ZaloQrLoginService _service(_QrAdapter adapter) {
  final dio = Dio(
    BaseOptions(responseType: ResponseType.plain, validateStatus: (_) => true),
  )..httpClientAdapter = adapter;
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
      'generate sends cliGenQR=0 and continue=zalo.me/pc; logininfo uses zalo.me/pc',
      () async {
        final adapter = _QrAdapter(scan: [_scanOk], confirm: [_confirmOk]);
        await _service(adapter).startLogin().drain<void>();

        final generate = adapter.to('/account/authen/qr/generate').single;
        expect(generate.form['cliGenQR'], '0');
        expect(generate.form['continue'], 'https://zalo.me/pc');
        final info = adapter.to('/account/logininfo').single;
        expect(info.form['continue'], 'https://zalo.me/pc');
        expect(
          generate.headers['Referer'],
          'https://id.zalo.me/account?continue=https%3A%2F%2Fchat.zalo.me%2F',
        );
      },
    );

    test('no verify-client request is sent', () async {
      final adapter = _QrAdapter(scan: [_scanOk], confirm: [_confirmOk]);
      await _service(adapter).startLogin().drain<void>();

      expect(
        adapter.requests.map((r) => r.path),
        isNot(contains('/account/verify-client')),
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
