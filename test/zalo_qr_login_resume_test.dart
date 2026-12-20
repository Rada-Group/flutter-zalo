import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_zalo/flutter_zalo.dart';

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

ResponseBody _scanOk() => _json({
  'error_code': 0,
  'data': {'display_name': 'Tài xế A', 'avatar': ''},
});

ResponseBody _confirmOk({String? url}) => _json({
  'error_code': 0,
  if (url != null) 'data': {'url': url},
});

class _RecordedRequest {
  _RecordedRequest({
    required this.uri,
    required this.path,
    required this.form,
    required this.receiveTimeout,
  });

  final Uri uri;
  final String path;
  final Map<String, String> form;
  final Duration? receiveTimeout;
}

class _ResumeTestAdapter implements HttpClientAdapter {
  _ResumeTestAdapter({this.onScan, this.onConfirm});

  final Future<ResponseBody> Function(
    RequestOptions options,
    int callIndex,
    Future<void>? cancelFuture,
  )?
  onScan;
  final Future<ResponseBody> Function(
    RequestOptions options,
    int callIndex,
    Future<void>? cancelFuture,
  )?
  onConfirm;

  final List<_RecordedRequest> requests = [];
  int generateCalls = 0;
  int waitingScanCalls = 0;
  int waitingConfirmCalls = 0;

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
      _RecordedRequest(
        uri: options.uri,
        path: path,
        form: form,
        receiveTimeout: options.receiveTimeout,
      ),
    );

    switch (path) {
      case '/account':
        return _html(
          '<script src="https://stc-zlogin.zdn.vn/main-1.0.0.js"></script>',
        );
      case '/account/logininfo':
      case '/account/verify-client':
      case '/account/checksession':
        return _json(const {'error_code': 0});
      case '/account/authen/qr/generate':
        generateCalls += 1;
        return _json({
          'data': {
            'code': generateCalls == 1 ? 'qr-code-1' : 'qr-code-r$generateCalls',
            'image': 'data:image/png;base64,${base64Encode(<int>[1, 2, 3])}',
          },
        });
      case '/account/authen/qr/waiting-scan':
        waitingScanCalls += 1;
        if (onScan == null) {
          throw StateError('Unexpected waiting-scan call #$waitingScanCalls');
        }
        return onScan!(options, waitingScanCalls, cancelFuture);
      case '/account/authen/qr/waiting-confirm':
        waitingConfirmCalls += 1;
        if (onConfirm == null) {
          throw StateError(
            'Unexpected waiting-confirm call #$waitingConfirmCalls',
          );
        }
        return onConfirm!(options, waitingConfirmCalls, cancelFuture);
      case '/jr/userinfo':
        return _json({
          'error_code': 0,
          'data': {
            'logged': true,
            'session_chat_valid': true,
            'info': {'name': 'Tài xế Zalo', 'avatar': ''},
          },
        });
      default:
        throw StateError('Unexpected request: ${options.uri}');
    }
  }
}

Dio _dio(_ResumeTestAdapter adapter) => Dio(
  BaseOptions(
    connectTimeout: const Duration(seconds: 20),
    receiveTimeout: const Duration(seconds: 110),
    sendTimeout: const Duration(seconds: 20),
    responseType: ResponseType.plain,
    validateStatus: (_) => true,
  ),
)..httpClientAdapter = adapter;

/// Helper that hangs until [cancelFuture] fires (simulating a suspended socket
/// that Dio cancels when the per-request CancelToken is cancelled).
Future<ResponseBody> _hangUntilCancelled(
  RequestOptions options,
  Future<void>? cancelFuture, {
  Completer<void>? started,
  Completer<void>? cancelled,
}) {
  started?.complete();
  final completer = Completer<ResponseBody>();
  cancelFuture?.whenComplete(() {
    if (cancelled != null && !cancelled.isCompleted) {
      cancelled.complete();
    }
    if (!completer.isCompleted) {
      completer.completeError(
        DioException(
          requestOptions: options,
          type: DioExceptionType.cancel,
        ),
      );
    }
  });
  return completer.future;
}

void main() {
  test(
    '1. hung waiting-scan past expiry + appResumed -> waiting-scan returns 8 -> '
    'waiting-confirm probe returns 0 -> scanned, confirmed, success with 1 generate',
    () async {
      final firstScanStarted = Completer<void>();
      final firstScanCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
              cancelled: firstScanCancelled,
            );
          }
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, index, cancelFuture) async {
          return _confirmOk(
            url: 'https://id.zalo.me/account/checksession?probe=1',
          );
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 50),
      );

      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      resumeController.add(null);

      await done.timeout(const Duration(seconds: 5));

      expect(firstScanCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 1);
      expect(adapter.waitingScanCalls, 2);
      expect(adapter.waitingConfirmCalls, 1);
      final confirmReq = adapter.requests.firstWhere(
        (r) => r.path == '/account/authen/qr/waiting-confirm',
      );
      expect(confirmReq.form['code'], 'qr-code-1');
      expect(confirmReq.receiveTimeout, const Duration(seconds: 5));
      expect(
        events.map((e) => e.type),
        [
          ZaloQrLoginEventType.generating,
          ZaloQrLoginEventType.qrGenerated,
          ZaloQrLoginEventType.scanned,
          ZaloQrLoginEventType.confirmed,
          ZaloQrLoginEventType.success,
        ],
      );
      final scanned = events.firstWhere(
        (e) => e.type == ZaloQrLoginEventType.scanned,
      );
      expect(scanned.profile?.displayName, 'Tài khoản Zalo');
      final checkSessionReqs = adapter.requests
          .where((r) => r.path == '/account/checksession')
          .toList();
      expect(checkSessionReqs, hasLength(1));
      expect(
        checkSessionReqs.single.uri.toString(),
        'https://id.zalo.me/account/checksession?probe=1',
      );
    },
  );

  test(
    '2. hung waiting-scan + appResumed cancels old poll and new poll returns scan payload -> success with 1 generate',
    () async {
      final firstScanStarted = Completer<void>();
      final firstScanCancelled = Completer<void>();
      final staleResolutionApplied = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var scanDelivered = false;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            firstScanStarted.complete();
            final completer = Completer<ResponseBody>();
            cancelFuture?.whenComplete(() {
              firstScanCancelled.complete();
              // Deliberately resolve with a bogus profile after cancellation
              // to prove a stale response for the cancelled poll is ignored.
              Timer(const Duration(milliseconds: 5), () {
                if (!completer.isCompleted) {
                  staleResolutionApplied.complete();
                  completer.complete(
                    _json({
                      'error_code': 0,
                      'data': {'display_name': 'STALE USER', 'avatar': ''},
                    }),
                  );
                }
              });
            });
            return completer.future;
          }
          scanDelivered = true;
          return _scanOk();
        },
        onConfirm: (_, _, _) async {
          if (!scanDelivered) {
            return _json(const {'error_code': 8});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));
      await staleResolutionApplied.future.timeout(const Duration(seconds: 2));

      expect(firstScanCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 1);
      expect(adapter.waitingScanCalls, 2);
      final scanned = events.firstWhere(
        (e) => e.type == ZaloQrLoginEventType.scanned,
      );
      expect(scanned.profile?.displayName, 'Tài xế A');
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '3. waiting-scan connectionError after local expiry does not refresh QR; next real server answer decides',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (options, index, _) async {
          if (index == 1) {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'offline after background resume',
            );
          }
          return _scanOk();
        },
        onConfirm: (_, _, _) async => _confirmOk(),
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 1);
      expect(adapter.waitingScanCalls, 2);
      expect(adapter.waitingConfirmCalls, 1);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '4. expired waiting-scan where D4 waiting-confirm probe returns 8 refreshes QR as before',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, index, _) async {
          if (index == 1) {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, index, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 2);
      expect(adapter.waitingConfirmCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '4b. expired waiting-scan where D4 waiting-confirm probe returns -14 refreshes QR',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, index, _) async {
          if (index == 1) {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': -14});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '4c. expired waiting-scan where D4 waiting-confirm probe hits connectionError refreshes QR',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, index, _) async {
          if (index == 1) {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'probe network failed',
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '4d. expired waiting-scan where D4 waiting-confirm probe hangs past 5s times out and refreshes QR',
    () async {
      final probeCancelled = Completer<void>();
      final adapter = _ResumeTestAdapter(
        onScan: (_, index, _) async {
          if (index == 1) {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, cancelFuture) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              cancelled: probeCancelled,
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 20));

      expect(probeCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '4e. D4 waiting-confirm probe uses original generated.code after status 4 rotation',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, index, _) async {
          if (index == 1) {
            return _json({
              'error_code': 0,
              'data': {
                'status': 4,
                'code': 'qr-code-rot',
                'token': 'tok-rot',
                'image':
                    'data:image/png;base64,${base64Encode(<int>[9, 9])}',
              },
            });
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, _, _) async => _confirmOk(),
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 20),
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      final confirmReq = adapter.requests.firstWhere(
        (r) => r.path == '/account/authen/qr/waiting-confirm',
      );
      expect(confirmReq.form['code'], 'qr-code-1');
      expect(adapter.generateCalls, 1);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '5. hung waiting-confirm + appResumed cancels old poll and new poll returns 0 -> success',
    () async {
      final firstConfirmStarted = Completer<void>();
      final firstConfirmCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _scanOk(),
        onConfirm: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstConfirmStarted,
              cancelled: firstConfirmCancelled,
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstConfirmStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      expect(firstConfirmCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 1);
      expect(adapter.waitingConfirmCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '6. expired waiting-scan where D4 waiting-confirm probe returns -13 throws ZaloLoginDeclinedException',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _json(const {'error_code': 8}),
        onConfirm: (_, _, _) async => _json(const {'error_code': -13}),
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );

      await expectLater(
        service.startLogin().drain<void>(),
        throwsA(isA<ZaloLoginDeclinedException>()),
      );
      expect(adapter.generateCalls, 1);
      expect(adapter.waitingConfirmCalls, 1);
    },
  );

  test(
    '7a. appResumed after success triggers no extra requests and no errors',
    () async {
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _scanOk(),
        onConfirm: (_, _, _) async => _confirmOk(),
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);
      final totalRequestsAfterSuccess = adapter.requests.length;

      resumeController.add(null);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(events.last.type, ZaloQrLoginEventType.success);
      expect(adapter.requests.length, totalRequestsAfterSuccess);
    },
  );

  test(
    '7b. appResumed after cancelToken.cancel triggers no extra requests and no errors',
    () async {
      final scanStarted = Completer<void>();
      final scanCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      final cancelToken = CancelToken();

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: scanStarted,
              cancelled: scanCancelled,
            );
          }
          return _scanOk();
        },
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final done = service
          .startLogin(
            cancelToken: cancelToken,
            appResumed: resumeController.stream,
          )
          .drain<void>();

      await scanStarted.future;
      cancelToken.cancel('user_left');
      await expectLater(
        done,
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      expect(scanCancelled.isCompleted, isTrue);
      final totalRequestsAfterCancel = adapter.requests.length;

      resumeController.add(null);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(adapter.requests.length, totalRequestsAfterCancel);
    },
  );

  test(
    'onServerResponse fires when waiting-scan answers error_code 8 before expiry',
    () async {
      final firstScanStarted = Completer<void>();
      final sawScanWaiting = Completer<void>();
      final releaseThirdScan = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var serverResponses = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          if (index == 2) {
            if (!sawScanWaiting.isCompleted) {
              sawScanWaiting.complete();
            }
            return _json(const {'error_code': 8});
          }
          await releaseThirdScan.future;
          return _scanOk();
        },
        onConfirm: (options, _, cancelFuture) async {
          if (serverResponses == 0) {
            return _hangUntilCancelled(options, cancelFuture);
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final done = service
          .startLogin(
            appResumed: resumeController.stream,
            onServerResponse: () => serverResponses += 1,
          )
          .drain<void>();

      await firstScanStarted.future;
      expect(serverResponses, 0);
      resumeController.add(null);
      await sawScanWaiting.future.timeout(const Duration(seconds: 2));
      // Give the microtask for waiting-scan #2 response to invoke the callback
      // BEFORE releasing waiting-scan #3, proving error_code 8 itself fired it.
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(serverResponses, 1);

      releaseThirdScan.complete();
      await done.timeout(const Duration(seconds: 5));
    },
  );

  test(
    '11. quick resume before expiry: waiting-scan keeps returning 8 while parallel waiting-confirm returns 0 -> success with 1 generate',
    () async {
      final firstScanStarted = Completer<void>();
      final firstScanCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
              cancelled: firstScanCancelled,
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, index, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      expect(firstScanCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 1);
      expect(adapter.waitingConfirmCalls, 1);
      final confirmReq = adapter.requests.firstWhere(
        (r) => r.path == '/account/authen/qr/waiting-confirm',
      );
      expect(confirmReq.form['code'], 'qr-code-1');
      expect(
        events.where((e) => e.type == ZaloQrLoginEventType.qrGenerated),
        hasLength(1),
      );
      expect(
        events.map((e) => e.type),
        [
          ZaloQrLoginEventType.generating,
          ZaloQrLoginEventType.qrGenerated,
          ZaloQrLoginEventType.scanned,
          ZaloQrLoginEventType.confirmed,
          ZaloQrLoginEventType.success,
        ],
      );
      final scanned = events.firstWhere(
        (e) => e.type == ZaloQrLoginEventType.scanned,
      );
      expect(scanned.profile?.displayName, 'Tài khoản Zalo');
    },
  );

  test(
    '12. quick resume: parallel waiting-confirm returns unknown error -1 (logged and stopped) while waiting-scan finishes normally -> success',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmFailed = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          await confirmFailed.future.timeout(const Duration(seconds: 2));
          return _scanOk();
        },
        onConfirm: (options, index, _) async {
          if (index == 1) {
            confirmFailed.complete();
            return _json(const {'error_code': -1});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 1);
      expect(adapter.waitingConfirmCalls, 2);
      final scanned = events.firstWhere(
        (e) => e.type == ZaloQrLoginEventType.scanned,
      );
      expect(scanned.profile?.displayName, 'Tài xế A');
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '13. quick resume with no scan: both loops return 8 before expiry without error or refresh, then refresh once expired',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var confirmWaitingCalls = 0;
      var scanWaitingCalls = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            scanWaitingCalls += 1;
            await Future<void>.delayed(const Duration(milliseconds: 25));
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, index, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            confirmWaitingCalls += 1;
            await Future<void>.delayed(const Duration(milliseconds: 25));
            return _json(const {'error_code': 8});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 1200),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 8));

      expect(confirmWaitingCalls, greaterThanOrEqualTo(2));
      expect(scanWaitingCalls, greaterThanOrEqualTo(2));
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    '14. late result from the cancelled parallel loop does not emit events or change state',
    () async {
      final firstScanStarted = Completer<void>();
      final secondScanCancelled = Completer<void>();
      final staleScanCompleted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final completer = Completer<ResponseBody>();
          cancelFuture?.whenComplete(() {
            if (!secondScanCancelled.isCompleted) {
              secondScanCancelled.complete();
            }
            Timer(const Duration(milliseconds: 10), () {
              if (!staleScanCompleted.isCompleted) {
                staleScanCompleted.complete();
              }
              if (!completer.isCompleted) {
                completer.complete(
                  _json({
                    'error_code': 0,
                    'data': {'display_name': 'STALE SCANNER', 'avatar': ''},
                  }),
                );
              }
            });
          });
          return completer.future;
        },
        onConfirm: (_, _, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 15));
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));
      await staleScanCompleted.future.timeout(const Duration(seconds: 2));

      expect(secondScanCancelled.isCompleted, isTrue);
      final scannedEvents = events
          .where((e) => e.type == ZaloQrLoginEventType.scanned)
          .toList();
      expect(scannedEvents, hasLength(1));
      expect(scannedEvents.single.profile?.displayName, 'Tài khoản Zalo');
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'D7 second appResumed cancels both active parallel loops and immediately retries without spawning a third loop',
    () async {
      final firstScanStarted = Completer<void>();
      final secondScanStarted = Completer<void>();
      final secondScanCancelled = Completer<void>();
      final firstConfirmStarted = Completer<void>();
      final firstConfirmCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          if (index == 2) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: secondScanStarted,
              cancelled: secondScanCancelled,
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstConfirmStarted,
              cancelled: firstConfirmCancelled,
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await Future.wait([secondScanStarted.future, firstConfirmStarted.future]);
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      expect(secondScanCancelled.isCompleted, isTrue);
      expect(firstConfirmCancelled.isCompleted, isTrue);
      expect(adapter.waitingConfirmCalls, 2);
      expect(adapter.generateCalls, 1);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'D7 parallel waiting-confirm returning -13 throws ZaloLoginDeclinedException',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          return _hangUntilCancelled(options, cancelFuture);
        },
        onConfirm: (_, _, _) async => _json(const {'error_code': -13}),
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .drain<void>();

      await firstScanStarted.future;
      resumeController.add(null);

      await expectLater(done, throwsA(isA<ZaloLoginDeclinedException>()));
      expect(adapter.generateCalls, 1);
    },
  );

  test(
    'D7 parallel waiting-confirm returning -14 skips redundant D4 probe, does not fire onServerResponse, and refreshes QR',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var firstQrConfirmCalls = 0;
      var serverResponses = 0;
      int? serverResponsesOnRefresh;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _hangUntilCancelled(options, cancelFuture);
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            firstQrConfirmCalls += 1;
            return _json(const {'error_code': -14});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(
            appResumed: resumeController.stream,
            onServerResponse: () => serverResponses += 1,
          )
          .forEach((event) {
            events.add(event);
            if (event.type == ZaloQrLoginEventType.qrGenerated &&
                event.qrCode == 'qr-code-r2') {
              serverResponsesOnRefresh = serverResponses;
            }
          });

      await firstScanStarted.future;
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      expect(firstQrConfirmCalls, 1);
      expect(serverResponsesOnRefresh, 0);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  // ---------------------------------------------------------------------------
  // R1 fix round 1 tests (items 1-4, 6-9)
  // ---------------------------------------------------------------------------

  test(
    'R1-1a. waiting-scan HTTP 500 surfaces ZaloLoginException on stream with no unhandled zone errors',
    () async {
      final unhandledErrors = <Object>[];
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _json(const {'error_code': 1}, status: 500),
      );
      final service = ZaloQrLoginService(client: _dio(adapter));

      Object? streamError;
      final done = Completer<void>();
      runZonedGuarded(
        () {
          service.startLogin().listen(
            (_) {},
            onError: (Object error) {
              streamError = error;
              if (!done.isCompleted) done.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
        },
        (error, _) => unhandledErrors.add(error),
      );

      await done.future.timeout(const Duration(seconds: 5));
      expect(streamError, isA<ZaloLoginException>());
      expect(unhandledErrors, isEmpty);
    },
  );

  test(
    'R1-1b. parallel waiting-confirm HTTP 500 stops only confirm loop with no unhandled errors while waiting-scan succeeds',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmFailed = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      final unhandledErrors = <Object>[];
      final events = <ZaloQrLoginEvent>[];

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          await confirmFailed.future.timeout(const Duration(seconds: 2));
          return _scanOk();
        },
        onConfirm: (_, index, _) async {
          if (index == 1) {
            confirmFailed.complete();
            return _json(const {'error_code': 1}, status: 500);
          }
          return _confirmOk();
        },
      );
      final service = ZaloQrLoginService(client: _dio(adapter));

      final done = Completer<void>();
      runZonedGuarded(
        () {
          service
              .startLogin(appResumed: resumeController.stream)
              .listen(
                events.add,
                onError: (Object e, StackTrace st) {
                  if (!done.isCompleted) done.completeError(e, st);
                },
                onDone: () {
                  if (!done.isCompleted) done.complete();
                },
              );
        },
        (error, _) => unhandledErrors.add(error),
      );

      await firstScanStarted.future;
      resumeController.add(null);
      await done.future.timeout(const Duration(seconds: 5));

      expect(unhandledErrors, isEmpty);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-1c. waiting-scan malformed JSON surfaces FormatException on stream with no unhandled errors',
    () async {
      final unhandledErrors = <Object>[];
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => ResponseBody.fromString(
          '<html>not json</html>',
          200,
          headers: {
            Headers.contentTypeHeader: ['text/html'],
          },
        ),
      );
      final service = ZaloQrLoginService(client: _dio(adapter));

      Object? streamError;
      final done = Completer<void>();
      runZonedGuarded(
        () {
          service.startLogin().listen(
            (_) {},
            onError: (Object error) {
              streamError = error;
              if (!done.isCompleted) done.complete();
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
          );
        },
        (error, _) => unhandledErrors.add(error),
      );

      await done.future.timeout(const Duration(seconds: 5));
      expect(streamError, isA<FormatException>());
      expect(unhandledErrors, isEmpty);
    },
  );

  test(
    'R1-2. cancelling login during retry sleep closes stream immediately and cancels appResumed subscription',
    () async {
      final scanHitError = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      final cancelToken = CancelToken();

      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          if (!scanHitError.isCompleted) scanHitError.complete();
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'network down',
          );
        },
      );
      final service = ZaloQrLoginService(client: _dio(adapter));

      final done = service
          .startLogin(
            cancelToken: cancelToken,
            appResumed: resumeController.stream,
          )
          .drain<void>();

      await scanHitError.future.timeout(const Duration(seconds: 2));
      expect(resumeController.hasListener, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      cancelToken.cancel('user_left');

      await expectLater(
        done.timeout(const Duration(seconds: 2)),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      expect(resumeController.hasListener, isFalse);
    },
  );

  test(
    'R1-3. parallel waiting-confirm TimeoutException before any server 8 after expiry retries instead of expiring',
    () async {
      final firstScanStarted = Completer<void>();
      final secondScanRelease = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          await secondScanRelease.future;
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, index, cancelFuture) async {
          if (index == 1) {
            // Hang past 5s timeout while waiting-scan has NOT received any 8.
            return _hangUntilCancelled(options, cancelFuture);
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 50),
        transientErrorGraceAfterExpiry: const Duration(seconds: 20),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      resumeController.add(null);

      // Wait until the first parallel confirm call timed out (5s) and retried
      // after _pollRetryDelay (2s); waiting-scan has NOT received any 8 yet.
      await done.timeout(const Duration(seconds: 10));
      if (!secondScanRelease.isCompleted) {
        secondScanRelease.complete();
      }

      expect(adapter.generateCalls, 1);
      expect(adapter.waitingConfirmCalls, greaterThanOrEqualTo(2));
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-4a. prolonged connectionError past expiresAt + grace period in waiting-scan runs D4 probe then refreshes QR',
    () async {
      var qr1ConfirmProbed = false;
      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'prolonged offline',
            );
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmProbed = true;
            return _json(const {'error_code': 8});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 30),
        transientErrorGraceAfterExpiry: const Duration(milliseconds: 50),
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(qr1ConfirmProbed, isTrue);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-4b. prolonged connectionError past expiresAt + grace period in waiting-confirm throws ZaloQrExpiredException',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _scanOk(),
        onConfirm: (options, _, _) async {
          throw DioException.connectionError(
            requestOptions: options,
            reason: 'prolonged offline during confirm',
          );
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 30),
        transientErrorGraceAfterExpiry: const Duration(milliseconds: 50),
      );

      await expectLater(
        service.startLogin().drain<void>().timeout(const Duration(seconds: 5)),
        throwsA(isA<ZaloQrExpiredException>()),
      );
      expect(adapter.generateCalls, 1);
    },
  );

  test(
    'R1-6. immediate error_code 8 responses keep at most 4 requests per loop in 3 seconds',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      final cancelToken = CancelToken();
      var scan8Calls = 0;
      var confirm8Calls = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          scan8Calls += 1;
          return _json(const {'error_code': 8});
        },
        onConfirm: (_, _, _) async {
          confirm8Calls += 1;
          return _json(const {'error_code': 8});
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final done = service
          .startLogin(
            cancelToken: cancelToken,
            appResumed: resumeController.stream,
          )
          .drain<void>();

      await firstScanStarted.future;
      resumeController.add(null);
      await Future<void>.delayed(const Duration(seconds: 3));
      cancelToken.cancel('test_done');

      await expectLater(
        done.timeout(const Duration(seconds: 2)),
        throwsA(isA<DioException>()),
      );
      expect(scan8Calls, lessThanOrEqualTo(4));
      expect(confirm8Calls, lessThanOrEqualTo(4));
    },
  );

  test(
    'R1-7a. D4 probe HTTP 500 is treated as notConfirmed and refreshes QR',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 1}, status: 500);
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-7b. D4 probe malformed JSON is treated as notConfirmed and refreshes QR',
    () async {
      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return ResponseBody.fromString('not-json', 200);
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-8. parallel waiting-confirm unexpected error -1 does NOT invoke onServerResponse',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmReturnedMinusOne = Completer<void>();
      final releaseScan = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var serverResponses = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          await releaseScan.future;
          return _scanOk();
        },
        onConfirm: (_, index, _) async {
          if (index == 1) {
            if (!confirmReturnedMinusOne.isCompleted) {
              confirmReturnedMinusOne.complete();
            }
            return _json(const {'error_code': -1});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final done = service
          .startLogin(
            appResumed: resumeController.stream,
            onServerResponse: () => serverResponses += 1,
          )
          .drain<void>();

      await firstScanStarted.future;
      resumeController.add(null);
      await confirmReturnedMinusOne.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(serverResponses, 0);

      releaseScan.complete();
      await done.timeout(const Duration(seconds: 5));
    },
  );

  test(
    'R1-9a. appResumed after status 4 rotation sends original generated.code on parallel waiting-confirm',
    () async {
      final secondScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _json({
              'error_code': 0,
              'data': {
                'status': 4,
                'code': 'qr-code-rot',
                'token': 'tok-rot',
                'image':
                    'data:image/png;base64,${base64Encode(<int>[9, 9])}',
              },
            });
          }
          if (index == 2) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: secondScanStarted,
            );
          }
          return _hangUntilCancelled(options, cancelFuture);
        },
        onConfirm: (_, _, _) async => _confirmOk(),
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(seconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await secondScanStarted.future.timeout(const Duration(seconds: 2));
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 5));

      final confirmReq = adapter.requests.firstWhere(
        (r) => r.path == '/account/authen/qr/waiting-confirm',
      );
      expect(confirmReq.form['code'], 'qr-code-1');
      final lastScanReq = adapter.requests.lastWhere(
        (r) => r.path == '/account/authen/qr/waiting-scan',
      );
      expect(lastScanReq.form['code'], 'qr-code-rot');
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-9b. scanExpiryTimer refreshes QR after 5s when parallel confirm started before expiry hangs and scan gets 8 after expiry',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmStarted = Completer<void>();
      final confirmCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, cancelFuture) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: confirmStarted,
              cancelled: confirmCancelled,
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 80),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      resumeController.add(null);
      await confirmStarted.future.timeout(const Duration(seconds: 2));
      await done.timeout(const Duration(seconds: 10));

      expect(confirmCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R1-9c. parallel confirm 5s TimeoutException after scanExpired refreshes QR',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmCancelled = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, cancelFuture) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              cancelled: confirmCancelled,
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 50),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 80));
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 10));

      expect(confirmCancelled.isCompleted, isTrue);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  // ---------------------------------------------------------------------------
  // R2 fix round 2 tests (N1, N2, N3)
  // ---------------------------------------------------------------------------

  test(
    'R2-N1a. app suspended longer than expiry + grace, first request after resume hits connectionError, next confirm returns 0 -> success with 1 generate',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var postResumeScanCalls = 0;
      var confirmCalls = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          postResumeScanCalls += 1;
          if (postResumeScanCalls == 1) {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'ios network not ready on resume',
            );
          }
          return _json(const {'error_code': 8});
        },
        onConfirm: (options, _, _) async {
          confirmCalls += 1;
          if (confirmCalls <= 2) {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'ios network not ready on resume',
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 50),
        transientErrorGraceAfterExpiry: const Duration(milliseconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      // Stay suspended longer than qrExpiresAfter (50ms) + grace (100ms).
      await Future<void>.delayed(const Duration(milliseconds: 250));
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 10));

      expect(adapter.generateCalls, 1);
      expect(confirmCalls, greaterThanOrEqualTo(3));
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N1b. continuous connectionError lasting past grace after resume triggers expiry path (D4 probe then refresh)',
    () async {
      final firstScanStarted = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      var qr1ConfirmCalls = 0;

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'still offline after resume',
            );
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmCalls += 1;
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'still offline during probe',
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: const Duration(milliseconds: 50),
        transientErrorGraceAfterExpiry: const Duration(milliseconds: 100),
      );
      final events = <ZaloQrLoginEvent>[];
      final done = service
          .startLogin(appResumed: resumeController.stream)
          .forEach(events.add);

      await firstScanStarted.future;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      resumeController.add(null);
      await done.timeout(const Duration(seconds: 10));

      expect(qr1ConfirmCalls, greaterThanOrEqualTo(2));
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N2a. D4 probe retries once on connectionError and succeeds with 1 generate when retry returns 0',
    () async {
      var qr1ConfirmCalls = 0;
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _json(const {'error_code': 8}),
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmCalls += 1;
            if (qr1ConfirmCalls == 1) {
              throw DioException.connectionError(
                requestOptions: options,
                reason: 'transient probe error',
              );
            }
            return _confirmOk();
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 6));

      expect(qr1ConfirmCalls, 2);
      expect(adapter.generateCalls, 1);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N2b. D4 probe retries once on connectionError and refreshes QR if retry also fails transiently',
    () async {
      var qr1ConfirmCalls = 0;
      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmCalls += 1;
            throw DioException.connectionError(
              requestOptions: options,
              reason: 'persistent transient probe error',
            );
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 6));

      expect(qr1ConfirmCalls, 2);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N2c. D4 probe retries once on 5s timeout and succeeds with 1 generate when retry returns 0',
    () async {
      var qr1ConfirmCalls = 0;
      final adapter = _ResumeTestAdapter(
        onScan: (_, _, _) async => _json(const {'error_code': 8}),
        onConfirm: (options, _, cancelFuture) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmCalls += 1;
            if (qr1ConfirmCalls == 1) {
              return _hangUntilCancelled(options, cancelFuture);
            }
            return _confirmOk();
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 12));

      expect(qr1ConfirmCalls, 2);
      expect(adapter.generateCalls, 1);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N2d. D4 probe non-transient HTTP 500 does not retry and refreshes QR immediately',
    () async {
      var qr1ConfirmCalls = 0;
      final adapter = _ResumeTestAdapter(
        onScan: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            return _json(const {'error_code': 8});
          }
          return _scanOk();
        },
        onConfirm: (options, _, _) async {
          final form = Map<String, String>.from(options.data as Map);
          if (form['code'] == 'qr-code-1') {
            qr1ConfirmCalls += 1;
            return _json(const {'error_code': 1}, status: 500);
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(
        client: _dio(adapter),
        qrExpiresAfter: Duration.zero,
      );
      final events = <ZaloQrLoginEvent>[];
      await service
          .startLogin()
          .forEach(events.add)
          .timeout(const Duration(seconds: 5));

      expect(qr1ConfirmCalls, 1);
      expect(adapter.generateCalls, 2);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );

  test(
    'R2-N3. parallel waiting-confirm with malformed data type stops only confirm loop with no unhandled errors while waiting-scan succeeds',
    () async {
      final firstScanStarted = Completer<void>();
      final confirmAnswered = Completer<void>();
      final resumeController = StreamController<void>.broadcast();
      addTearDown(resumeController.close);
      final unhandledErrors = <Object>[];
      final events = <ZaloQrLoginEvent>[];

      final adapter = _ResumeTestAdapter(
        onScan: (options, index, cancelFuture) async {
          if (index == 1) {
            return _hangUntilCancelled(
              options,
              cancelFuture,
              started: firstScanStarted,
            );
          }
          await confirmAnswered.future.timeout(const Duration(seconds: 2));
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return _scanOk();
        },
        onConfirm: (_, index, _) async {
          if (index == 1) {
            confirmAnswered.complete();
            return _json(const {'error_code': 0, 'data': 'not-a-map'});
          }
          return _confirmOk();
        },
      );

      final service = ZaloQrLoginService(client: _dio(adapter));
      final done = Completer<void>();
      runZonedGuarded(
        () {
          service
              .startLogin(appResumed: resumeController.stream)
              .listen(
                events.add,
                onError: (Object e, StackTrace st) {
                  if (!done.isCompleted) done.completeError(e, st);
                },
                onDone: () {
                  if (!done.isCompleted) done.complete();
                },
              );
        },
        (error, _) => unhandledErrors.add(error),
      );

      await firstScanStarted.future;
      resumeController.add(null);
      await done.future.timeout(const Duration(seconds: 5));

      expect(unhandledErrors, isEmpty);
      expect(events.last.type, ZaloQrLoginEventType.success);
    },
  );
}
