import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:frosty/utils/hls_ad_block_proxy.dart';

final _epoch = DateTime.utc(2026);

/// Fake Twitch: every session exposes the same live timeline, and sessions in
/// [adSessions] have segments from [adStart] on replaced by ads.
class _FakeTwitch {
  late final HttpServer server;
  int head = 10;
  int adStart = 1 << 30;
  Set<String> adSessions = {};
  final opened = <String>[];

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.pathSegments;
      request.response.write(
        path.first == 'master' ? _master(path[1]) : _media(path[1], path[2]),
      );
      await request.response.close();
    });
  }

  Uri master(String session) =>
      Uri.parse('http://127.0.0.1:${server.port}/master/$session');

  Future<Uri?> backup(String playerType) async {
    opened.add(playerType);
    return master(playerType);
  }

  String _master(String session) =>
      '#EXTM3U\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=6000000,CODECS="avc1.64002A,mp4a.40.2",'
      'RESOLUTION=1920x1080,FRAME-RATE=60.000\n'
      'http://127.0.0.1:${server.port}/media/$session/1080\n'
      '#EXT-X-STREAM-INF:BANDWIDTH=1000000,CODECS="avc1.4D401F,mp4a.40.2",'
      'RESOLUTION=640x360,FRAME-RATE=30.000\n'
      'http://127.0.0.1:${server.port}/media/$session/360\n';

  String _media(String session, String quality) {
    final ads = adSessions.contains(session);
    final first = head - 5;
    final buffer = StringBuffer(
      '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n'
      '#EXT-X-MEDIA-SEQUENCE:$first\n',
    );
    if (ads && head >= adStart) {
      buffer.writeln(
        '#EXT-X-DATERANGE:ID="stitched-ad-1",CLASS="twitch-stitched-ad"',
      );
    }
    for (var i = first; i <= head; i++) {
      final ad = ads && i >= adStart;
      if (ads && i == adStart) buffer.writeln('#EXT-X-DISCONTINUITY');
      buffer
        ..writeln(
          '#EXT-X-PROGRAM-DATE-TIME:'
          '${_epoch.add(Duration(seconds: i * 2)).toIso8601String()}',
        )
        ..writeln('#EXTINF:2.000,${ad ? 'Amazon|1' : 'live'}')
        ..writeln(
          ad
              ? 'https://cdn.test/AD/$quality/$i.ts'
              : 'https://cdn.test/$session/$quality/$i.ts',
        );
    }
    return buffer.toString();
  }
}

Future<(int, String)> _get(Uri uri) async {
  final client = HttpClient();
  final response = await (await client.getUrl(uri)).close();
  final body = await response.transform(utf8.decoder).join();
  client.close();
  return (response.statusCode, body);
}

Map<int, String> _segments(String playlist) {
  var sequence = int.parse(
    RegExp(r'#EXT-X-MEDIA-SEQUENCE:(\d+)').firstMatch(playlist)![1]!,
  );
  return {
    for (final line in const LineSplitter().convert(playlist))
      if (line.startsWith('http')) sequence++: line,
  };
}

void main() {
  late _FakeTwitch twitch;
  late HlsAdBlockProxy proxy;
  late List<Uri> variants;
  final events = <String>[];

  Future<void> open({
    Duration startupBudget = const Duration(seconds: 1),
  }) async {
    proxy = HlsAdBlockProxy(
      masterUrl: twitch.master('original'),
      headers: const {},
      backupMasterUrl: twitch.backup,
      onEvent: (event, _) => events.add(event),
      startupSearchBudget: startupBudget,
    );
    final (status, master) = await _get(await proxy.start());
    expect(status, HttpStatus.ok);
    variants = [
      for (final line in const LineSplitter().convert(master))
        if (line.startsWith('http')) Uri.parse(line),
    ];
    expect(variants, hasLength(2));
    expect(variants.every((v) => v.host == '127.0.0.1'), isTrue);
  }

  Future<String> media([int index = 0]) async {
    final (status, body) = await _get(variants[index]);
    expect(status, HttpStatus.ok);
    expect(body, isNot(contains('/AD/')));
    expect(playlistHasAds(body), isFalse);
    return body;
  }

  setUp(() async {
    events.clear();
    twitch = _FakeTwitch();
    await twitch.start();
  });

  tearDown(() async {
    await proxy.close();
    await twitch.server.close(force: true);
  });

  test('passes the original stream through while there is no ad', () async {
    await open();
    final segments = _segments(await media());
    expect(segments.keys, [5, 6, 7, 8, 9, 10]);
    expect(segments.values.every((u) => u.contains('/original/')), isTrue);
  });

  test('replaces a mid-roll and keeps published segments stable', () async {
    await open();
    twitch
      ..adStart = 13
      ..adSessions = {'original', 'embed'};
    final seen = <int, String>{};
    var lastFirst = 0;
    for (twitch.head = 10; twitch.head <= 30; twitch.head++) {
      if (twitch.head == 22) twitch.adSessions = {};
      final segments = _segments(await media());
      expect(segments.keys.last, twitch.head, reason: 'must not stall');
      expect(segments.keys.first, greaterThanOrEqualTo(lastFirst));
      lastFirst = segments.keys.first;
      segments.forEach((sequence, uri) {
        expect(seen.putIfAbsent(sequence, () => uri), uri);
        expect(uri, endsWith('/$sequence.ts'));
      });
    }
    // Everything from the ad on comes from one of the clean sessions.
    expect(seen[13], isNot(anyOf(contains('/original/'), contains('/embed/'))));
    expect(seen[30], contains('/original/'));
    expect(events, ['ad_block_blocking', 'ad_block_ad_finished']);
  });

  test('holds instead of showing an ad when every session has one', () async {
    await open();
    await media();
    twitch
      ..adStart = 12
      ..adSessions = {'original', ...HlsAdBlockProxy.backupPlayerTypes};
    twitch.head = 14;
    expect(_segments(await media()).keys.last, 11);
    twitch.head = 16;
    expect(_segments(await media()).keys.last, 11);
    expect(events, ['ad_block_holding']);

    twitch.adSessions = {};
    twitch.head = 17;
    expect(_segments(await media()).keys.last, 17);
  });

  test(
    'starts on an ad-free session when the stream opens with an ad',
    () async {
      twitch
        ..adStart = 0
        ..adSessions = {'original', 'embed', 'site', 'autoplay'};
      await open();
      final segments = _segments(await media());
      expect(segments.keys.last, 10);
      expect(
        segments.values.every(
          (u) => [
            'mobile',
            'popout',
            'mobile_web',
          ].any((type) => u.contains('/$type/1080/')),
        ),
        isTrue,
      );
    },
  );

  test('never serves a pre-roll even when no session is clean', () async {
    twitch
      ..adStart = 0
      ..adSessions = {'original', ...HlsAdBlockProxy.backupPlayerTypes};
    await open(startupBudget: const Duration(milliseconds: 600));
    final (status, body) = await _get(variants[0]);
    expect(status, HttpStatus.serviceUnavailable);
    expect(body, isEmpty);
  });

  test('keeps sequence numbers aligned across a quality switch', () async {
    await open();
    twitch
      ..adStart = 11
      ..adSessions = {'original', 'embed'};
    twitch.head = 12;
    final high = _segments(await media());
    final low = _segments(await media(1));
    expect(low.keys.last, high.keys.last);
    expect(low.values.last, contains('/360/12.ts'));
  });

  test('survives a reclaimed listening socket on the same URL', () async {
    await open();
    await proxy.ensureRunning();
    expect(events, isEmpty);
    await media();
  });

  test('rejects requests without the secret path', () async {
    await open();
    final (status, _) = await _get(
      proxy.localMasterUrl.replace(path: '/other/master.m3u8'),
    );
    expect(status, HttpStatus.notFound);
  });
}
