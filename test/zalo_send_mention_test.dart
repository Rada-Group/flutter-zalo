import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_zalo/flutter_zalo.dart';

// Valid base64 for a 16-byte AES key.
const _secretKey = 'AAAAAAAAAAAAAAAAAAAAAA==';

const _quote = ZaloQuote(
  ownerId: '111222333',
  ownerName: 'Phạm Hải',
  msgId: 'global-1',
  cliMsgId: 'cli-1',
  msgType: 'webchat',
  timestamp: '1713340800000',
  content: 'csct 1k mai dịch - tpbg 200k alo',
  ttl: 0,
);

const _mention = ZaloMention(uid: '111222333', position: 0, length: 9, type: 0);

/// Records the path and decoded params of the last send request.
class _SendAdapter implements HttpClientAdapter {
  String? path;
  Map<String, dynamic>? params;

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    path = options.uri.path;
    params =
        jsonDecode(
              decodeZaloPayload(
                _secretKey,
                (options.data as Map<String, String>)['params']!,
              ),
            )
            as Map<String, dynamic>;
    return ResponseBody.fromString(
      jsonEncode({
        'error_code': 0,
        'data': encodeZaloPayload(
          _secretKey,
          jsonEncode({
            'error_code': 0,
            'data': {'msgId': 42},
          }),
        ),
      }),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

void main() {
  late _SendAdapter adapter;
  late ZaloDartClient client;

  setUp(() {
    adapter = _SendAdapter();
    client = ZaloDartClient.fromSnapshot(
      ZaloConnectionSnapshot(
        credentials: const ZaloCredentials(
          cookie: 'c',
          imei: 'i',
          userAgent: 'ua',
        ),
        profile: const ZaloProfile(displayName: 'T', avatarUrl: ''),
        session: ZaloSessionInfo(
          userId: 'uid-1',
          secretKey: _secretKey,
          serviceMap: const {
            'chat': ['https://chat.example.test'],
            'group': ['https://group.example.test'],
          },
          wsUrls: const ['wss://ws.example.test/'],
          settings: const {},
          extraVersions: const {},
        ),
      ),
      client: Dio()..httpClientAdapter = adapter,
    );
  });

  test('group quote carries mentionInfo next to the quoted message', () async {
    await client.sendMessage(
      content: '@Phạm Hải OK',
      threadId: 'group-1',
      threadType: ZaloThreadType.group,
      quote: _quote,
      mentions: const [_mention],
    );

    expect(adapter.path, '/api/group/quote');
    expect(adapter.params!['message'], '@Phạm Hải OK');
    expect(adapter.params!['qmsgOwner'], '111222333');
    // Zalo expects a JSON string, not a nested list.
    expect(jsonDecode(adapter.params!['mentionInfo'] as String), [
      {'pos': 0, 'uid': '111222333', 'len': 9, 'type': 0},
    ]);
  });

  test('group message without a quote uses the mention endpoint', () async {
    await client.sendMessage(
      content: '@Phạm Hải OK',
      threadId: 'group-1',
      threadType: ZaloThreadType.group,
      mentions: const [_mention],
    );

    expect(adapter.path, '/api/group/mention');
    expect(adapter.params!['mentionInfo'], isA<String>());
  });

  test('1-1 chat never carries mentions', () async {
    await client.sendMessage(
      content: '@Phạm Hải OK',
      threadId: 'user-1',
      threadType: ZaloThreadType.user,
      mentions: const [_mention],
    );

    expect(adapter.path, '/api/message/sms');
    expect(adapter.params!.containsKey('mentionInfo'), isFalse);
  });

  test('mentions without a uid or outside the text are dropped', () async {
    await client.sendMessage(
      content: 'OK',
      threadId: 'group-1',
      threadType: ZaloThreadType.group,
      mentions: const [
        ZaloMention(uid: '', position: 0, length: 2, type: 0),
        ZaloMention(uid: '1', position: -1, length: 2, type: 0),
        ZaloMention(uid: '1', position: 0, length: 0, type: 0),
        ZaloMention(uid: '1', position: 0, length: 3, type: 0),
      ],
    );

    expect(adapter.path, '/api/group/sendmsg');
    expect(adapter.params!.containsKey('mentionInfo'), isFalse);
  });

  test('a send without mentions keeps the previous payload', () async {
    await client.sendMessage(
      content: 'OK',
      threadId: 'group-1',
      threadType: ZaloThreadType.group,
      quote: _quote,
    );

    expect(adapter.path, '/api/group/quote');
    expect(adapter.params!.containsKey('mentionInfo'), isFalse);
  });
}
