import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Returns the master playlist URL for a playback session created with
/// [playerType], or null when no token could be obtained.
typedef BackupMasterUrlProvider = Future<Uri?> Function(String playerType);

typedef AdBlockEventCallback = void Function(
  String event,
  Map<String, Object?> details,
);

/// Whether a media playlist currently contains stitched-in ads.
bool playlistHasAds(String playlist) {
  const markers = [
    'twitch-stitched',
    'stitched-ad',
    'EXT-X-CUE-OUT',
    'CLASS="twitch-maf-ad"',
  ];
  if (markers.any(playlist.contains)) return true;

  var afterExtInf = false;
  for (final rawLine in const LineSplitter().convert(playlist)) {
    final line = rawLine.trim();
    if (line.startsWith('#EXTINF:')) {
      final comma = line.indexOf(',');
      final title = comma < 0 ? '' : line.substring(comma + 1).trim();
      if (title.isNotEmpty && title != 'live') return true;
      afterExtInf = true;
    } else if (line.isNotEmpty && !line.startsWith('#')) {
      if (afterExtInf &&
          (line.contains('/adsquared/') ||
              line.contains('/_404/') ||
              line.contains('/processing'))) {
        return true;
      }
      afterExtInf = false;
    }
  }
  return false;
}

bool _isAdSegment(String title, String uri) {
  final trimmed = title.trim();
  return (trimmed.isNotEmpty && trimmed != 'live') ||
      uri.contains('/adsquared/') ||
      uri.contains('/_404/') ||
      uri.contains('/processing');
}

/// One rendition listed in a master playlist.
class HlsVariant {
  final Uri uri;
  final String? groupId;
  final String? resolution;
  final double? frameRate;
  final String codec;

  const HlsVariant({
    required this.uri,
    this.groupId,
    this.resolution,
    this.frameRate,
    required this.codec,
  });

  int? get pixels {
    final parts = resolution?.split('x');
    if (parts == null || parts.length != 2) return null;
    final width = int.tryParse(parts[0]);
    final height = int.tryParse(parts[1]);
    return width == null || height == null ? null : width * height;
  }
}

final _attributePattern = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');

String _codecFamily(String? codecs) {
  for (final codec in (codecs ?? '').split(',').map((c) => c.trim())) {
    if (codec.startsWith('avc')) return 'avc';
    if (codec.startsWith('hev') || codec.startsWith('hvc')) return 'hevc';
    if (codec.startsWith('av01')) return 'av1';
  }
  return codecs == null ? 'unknown' : 'audio';
}

List<HlsVariant> parseHlsVariants(String master, Uri baseUri) {
  final lines = const LineSplitter().convert(master);
  final variants = <HlsVariant>[];
  for (var i = 0; i < lines.length - 1; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF:')) continue;
    final uri = lines[i + 1].trim();
    if (uri.isEmpty || uri.startsWith('#')) continue;
    final attributes = {
      for (final match in _attributePattern.allMatches(
        lines[i].substring(lines[i].indexOf(':') + 1),
      ))
        match[1]!: match[2]!.replaceAll('"', ''),
    };
    variants.add(
      HlsVariant(
        uri: baseUri.resolve(uri),
        groupId: attributes['VIDEO'] ?? attributes['STABLE-VARIANT-ID'],
        resolution: attributes['RESOLUTION'],
        frameRate: double.tryParse(attributes['FRAME-RATE'] ?? ''),
        codec: _codecFamily(attributes['CODECS']),
      ),
    );
  }
  return variants;
}

/// Picks the backup rendition closest to [target], never crossing codecs.
HlsVariant? matchHlsVariant(HlsVariant target, List<HlsVariant> candidates) {
  final sameCodec = candidates.where((c) => c.codec == target.codec).toList();
  if (target.groupId != null) {
    for (final candidate in sameCodec) {
      if (candidate.groupId == target.groupId) return candidate;
    }
  }
  final pixels = target.pixels;
  if (pixels == null) {
    for (final candidate in sameCodec) {
      if (candidate.pixels == null) return candidate;
    }
    return null;
  }
  for (final candidate in sameCodec) {
    if (candidate.resolution == target.resolution &&
        candidate.frameRate == target.frameRate) {
      return candidate;
    }
  }
  final sized = sameCodec.where((c) => c.pixels != null).toList()
    ..sort(
      (a, b) =>
          (a.pixels! - pixels).abs().compareTo((b.pixels! - pixels).abs()),
    );
  return sized.isEmpty ? null : sized.first;
}

class _Segment {
  final DateTime start;
  final double duration;
  final String title;
  final Uri uri;
  final String? map;
  final bool discontinuity;

  const _Segment({
    required this.start,
    required this.duration,
    required this.title,
    required this.uri,
    required this.map,
    required this.discontinuity,
  });

  DateTime get end =>
      start.add(Duration(microseconds: (duration * 1e6).round()));

  bool get isAd => _isAdSegment(title, uri.toString());
}

class _Slot {
  final int sequence;
  final DateTime start;
  final double duration;
  final int discontinuitySequence;

  /// Which session and discontinuity run the segment came from.
  final String source;

  const _Slot({
    required this.sequence,
    required this.start,
    required this.duration,
    required this.discontinuitySequence,
    required this.source,
  });

  DateTime get end =>
      start.add(Duration(microseconds: (duration * 1e6).round()));
}

/// Joins media playlists of different sessions into one continuous playlist.
///
/// AVPlayer requires a segment to keep its URI and sequence number for as long
/// as it is listed, so once published a segment never changes; a new session
/// only contributes segments after the last published one. Slots are shared by
/// all renditions, which keeps them aligned when the player switches quality.
class HlsTimeline {
  static const _maxSlots = 120;

  final _slots = <_Slot>[];
  final _published = <String, Map<int, _Segment>>{};

  /// Rewrites [playlist] for [variantKey]. Ad segments are never published:
  /// they are dropped, so at worst the picture holds until the ad is over.
  /// Returns null when that leaves nothing to play yet.
  String? publish({
    required String variantKey,
    required String source,
    required String playlist,
    required Uri baseUri,
  }) {
    final segments = _parseSegments(playlist, baseUri);
    if (segments == null || segments.isEmpty) {
      return playlistHasAds(playlist) ? null : _absoluteUris(playlist, baseUri);
    }

    final published = _published.putIfAbsent(variantKey, () => {});
    var sequence = _mediaSequence(playlist);
    var run = 0;
    for (final segment in segments) {
      if (segment.discontinuity) run++;
      if (segment.isAd) {
        sequence++;
        continue;
      }
      final slot = _slotFor(segment, sequence, '$source#$run');
      sequence++;
      if (slot != null) published.putIfAbsent(slot.sequence, () => segment);
    }

    if (_slots.length > _maxSlots) {
      _slots.removeRange(0, _slots.length - _maxSlots);
    }
    if (_slots.isEmpty) return null;
    final oldest = _slots.first.sequence;
    for (final entries in _published.values) {
      entries.removeWhere((key, _) => key < oldest);
    }

    // List a contiguous run of slots ending at the newest one, as long as the
    // window Twitch itself serves.
    final window = <(_Slot, _Segment)>[];
    for (final slot in _slots.reversed) {
      final segment = published[slot.sequence];
      if (segment == null) {
        if (window.isEmpty) continue;
        break;
      }
      window.insert(0, (slot, segment));
      if (window.length >= max(segments.length, 6)) break;
    }
    if (window.isEmpty) return null;

    final target = window
        .map((entry) => entry.$2.duration.round())
        .fold(_targetDuration(playlist), max);
    final buffer = StringBuffer()
      ..writeln('#EXTM3U')
      ..writeln('#EXT-X-VERSION:${window.any((e) => e.$2.map != null) ? 6 : 3}')
      ..writeln('#EXT-X-TARGETDURATION:$target')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:${window.first.$1.sequence}')
      ..writeln(
        '#EXT-X-DISCONTINUITY-SEQUENCE:'
        '${window.first.$1.discontinuitySequence}',
      );
    String? map;
    int? discontinuity;
    for (final (slot, segment) in window) {
      if (discontinuity != null &&
          discontinuity != slot.discontinuitySequence) {
        buffer.writeln('#EXT-X-DISCONTINUITY');
        map = null;
      }
      discontinuity = slot.discontinuitySequence;
      if (segment.map != null && segment.map != map) {
        buffer.writeln(segment.map);
      }
      map = segment.map;
      buffer
        ..writeln('#EXT-X-PROGRAM-DATE-TIME:${segment.start.toIso8601String()}')
        ..writeln(
          '#EXTINF:${segment.duration.toStringAsFixed(3)},${segment.title}',
        )
        ..writeln(segment.uri);
    }
    if (playlist.contains('#EXT-X-ENDLIST')) buffer.writeln('#EXT-X-ENDLIST');
    return buffer.toString();
  }

  _Slot? _slotFor(_Segment segment, int sourceSequence, String source) {
    if (_slots.isEmpty) {
      final slot = _Slot(
        sequence: sourceSequence,
        start: segment.start,
        duration: segment.duration,
        discontinuitySequence: 0,
        source: source,
      );
      _slots.add(slot);
      return slot;
    }
    for (final slot in _slots.reversed) {
      final tolerance = min(slot.duration, segment.duration) * 0.5e6;
      if (segment.start.difference(slot.start).inMicroseconds.abs() <
          tolerance) {
        return slot;
      }
      if (slot.start.isBefore(segment.start)) break;
    }

    final last = _slots.last;
    final gap = segment.start.difference(last.end).inMicroseconds / 1e6;
    if (gap < -0.5 * min(last.duration, segment.duration)) return null;
    final jumped = gap > max(last.duration, segment.duration);
    final slot = _Slot(
      // Keep counting across a pause so sequence numbers still advance by
      // roughly the number of segments that went by.
      sequence:
          last.sequence + 1 + (jumped ? (gap / segment.duration).floor() : 0),
      start: segment.start,
      duration: segment.duration,
      discontinuitySequence:
          last.discontinuitySequence +
          (jumped || last.source != source ? 1 : 0),
      source: source,
    );
    if (slot.sequence != last.sequence + 1) {
      _slots.clear();
      for (final entries in _published.values) {
        entries.clear();
      }
    }
    _slots.add(slot);
    return slot;
  }

  static int _mediaSequence(String playlist) =>
      _intTag(playlist, '#EXT-X-MEDIA-SEQUENCE:') ?? 0;

  static int _targetDuration(String playlist) =>
      _intTag(playlist, '#EXT-X-TARGETDURATION:') ?? 1;

  static int? _intTag(String playlist, String tag) {
    for (final line in const LineSplitter().convert(playlist)) {
      if (line.startsWith(tag)) {
        return int.tryParse(line.substring(tag.length).trim());
      }
    }
    return null;
  }

  static List<_Segment>? _parseSegments(String playlist, Uri baseUri) {
    final segments = <_Segment>[];
    DateTime? start;
    double? duration;
    String? map;
    var title = '';
    var discontinuity = false;
    for (final rawLine in const LineSplitter().convert(playlist)) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXT-X-PROGRAM-DATE-TIME:')) {
        start = DateTime.tryParse(line.substring(25))?.toUtc();
      } else if (line.startsWith('#EXTINF:')) {
        final comma = line.indexOf(',');
        duration = double.tryParse(
          line.substring(8, comma < 0 ? line.length : comma),
        );
        title = comma < 0 ? '' : line.substring(comma + 1);
      } else if (line.startsWith('#EXT-X-MAP:')) {
        map = _absoluteAttributeUri(line, baseUri);
      } else if (line == '#EXT-X-DISCONTINUITY') {
        discontinuity = true;
      } else if (line.startsWith('#EXT-X-KEY:') ||
          line.startsWith('#EXT-X-BYTERANGE:')) {
        return null;
      } else if (!line.startsWith('#')) {
        if (start == null || duration == null || duration <= 0) return null;
        final segment = _Segment(
          start: start,
          duration: duration,
          title: title,
          uri: baseUri.resolve(line),
          map: map,
          discontinuity: discontinuity,
        );
        segments.add(segment);
        start = segment.end;
        duration = null;
        discontinuity = false;
      }
    }
    return segments;
  }

  static String _absoluteAttributeUri(String line, Uri baseUri) =>
      line.replaceFirstMapped(
        RegExp('URI="([^"]*)"'),
        (match) => 'URI="${baseUri.resolve(match[1]!)}"',
      );

  static String _absoluteUris(String playlist, Uri baseUri) =>
      const LineSplitter()
          .convert(playlist)
          .map((line) {
            if (line.trim().isEmpty) return line;
            if (line.startsWith('#')) {
              return _absoluteAttributeUri(line, baseUri);
            }
            return baseUri.resolve(line.trim()).toString();
          })
          .join('\n');
}

class _Backup {
  final List<HlsVariant> variants;
  final DateTime createdAt = DateTime.now();
  bool wasClean = false;

  _Backup(this.variants);

  bool get isFresh =>
      DateTime.now().difference(createdAt) < const Duration(minutes: 10);
}

class _HttpResult {
  final int status;
  final String body;

  const _HttpResult(this.status, this.body);
}

/// Loopback HTTP server that sits between the native player and Twitch's
/// playlists and swaps in an ad-free session while ads are stitched into the
/// original one. Video segments are still fetched directly from Twitch.
///
/// The session swap follows S0undTV beta 148/149. Unlike S0undTV, ad segments
/// are never handed to the player, even when every session has an ad.
class HlsAdBlockProxy {
  /// `mobile` is how S0undTV opens streams. Measured side by side, half of the
  /// channels had ads with `site` and `embed` while none had with `mobile`.
  static const backupPlayerTypes = [
    'mobile',
    'popout',
    'mobile_web',
    'site',
    'embed',
    'autoplay',
  ];

  static String platformFor(String playerType) =>
      playerType == 'mobile' || playerType == 'autoplay' ? 'android' : 'web';

  final Uri masterUrl;
  final Map<String, String> headers;
  final BackupMasterUrlProvider backupMasterUrl;
  final AdBlockEventCallback? onEvent;

  /// How long one playlist request may wait for an ad-free session when
  /// there is still published video left to play.
  final Duration backupSearchBudget;

  /// The same when nothing is playing yet, e.g. for an ad before the stream.
  final Duration startupSearchBudget;

  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 15);
  final _path = _randomPath();
  final _timeline = HlsTimeline();
  final _backups = <String, _Backup>{};
  final _loading = <String, Future<_Backup?>>{};
  final _retryAt = <String, DateTime>{};
  final _startedAt = DateTime.now();

  HttpServer? _server;
  int _port = 0;
  List<HlsVariant> _variants = const [];
  bool _closed = false;

  /// Null while the original plays, a player type while that backup plays and
  /// an empty string while the picture holds until an ad-free session is found.
  String? _active;
  String? _lastGood;

  HlsAdBlockProxy({
    required this.masterUrl,
    required this.headers,
    required this.backupMasterUrl,
    this.onEvent,
    this.backupSearchBudget = const Duration(seconds: 2),
    this.startupSearchBudget = const Duration(seconds: 12),
  });

  String? get activeBackup => _active;

  Uri get localMasterUrl =>
      Uri.parse('http://127.0.0.1:$_port/$_path/master.m3u8');

  Future<Uri> start() async {
    await _bind();
    return localMasterUrl;
  }

  Future<void> _bind() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, _port);
    _server = server;
    _port = server.port;
    server.listen(_handle, onError: (_) {}, cancelOnError: false);
  }

  /// iOS can reclaim listening sockets while the app is suspended. Rebinds on
  /// the same port, so the URL the player holds stays valid.
  Future<void> ensureRunning() async {
    if (_closed) return;
    final probe = HttpClient()..connectionTimeout = const Duration(seconds: 1);
    try {
      final request = await probe.getUrl(
        Uri.parse('http://127.0.0.1:$_port/$_path/ping'),
      );
      final response = await request.close().timeout(
        const Duration(seconds: 1),
      );
      await response.drain<void>();
      if (response.statusCode == HttpStatus.noContent) return;
    } catch (_) {
      // Rebind below.
    } finally {
      probe.close(force: true);
    }
    if (_closed) return;
    try {
      await _server?.close(force: true);
      await _bind();
      _emit('ad_block_proxy_rebound');
    } catch (error) {
      _emit('ad_block_proxy_rebind_failed', {
        'error': error.runtimeType.toString(),
      });
    }
  }

  Future<void> close() async {
    _closed = true;
    _client.close(force: true);
    await _server?.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      if (segments.length != 2 || segments.first != _path) {
        response.statusCode = HttpStatus.notFound;
      } else if (segments.last == 'ping') {
        response.statusCode = HttpStatus.noContent;
      } else {
        final index = int.tryParse(segments.last.replaceFirst('.m3u8', ''));
        final _HttpResult result;
        if (segments.last == 'master.m3u8') {
          result = await _master();
        } else if (index != null && index >= 0 && index < _variants.length) {
          result = await _media(index);
        } else {
          result = const _HttpResult(HttpStatus.notFound, '');
        }
        response.statusCode = result.status;
        response.headers
          ..set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl')
          ..set(HttpHeaders.cacheControlHeader, 'no-cache, no-store');
        if (request.method != 'HEAD') response.write(result.body);
      }
    } catch (error) {
      _emit('ad_block_proxy_error', {'error': error.runtimeType.toString()});
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {
        // Headers were already sent.
      }
    }
    try {
      await response.close();
    } catch (_) {
      // The player went away.
    }
  }

  Future<_HttpResult> _master() async {
    final result = await _get(masterUrl);
    if (result.status != HttpStatus.ok) return result;
    final variants = parseHlsVariants(result.body, masterUrl);
    // Indexes must survive a reload of the master by the player.
    final merged = [..._variants];
    final lines = const LineSplitter().convert(result.body);
    var next = 0;
    for (var i = 0; i < lines.length; i++) {
      if (lines[i].isEmpty || lines[i].startsWith('#')) continue;
      if (next >= variants.length) break;
      final variant = variants[next++];
      var index = merged.indexWhere(
        (v) =>
            v.groupId == variant.groupId &&
            v.resolution == variant.resolution &&
            v.frameRate == variant.frameRate &&
            v.codec == variant.codec,
      );
      if (index < 0) {
        index = merged.length;
        merged.add(variant);
      } else {
        merged[index] = variant;
      }
      lines[i] = 'http://127.0.0.1:$_port/$_path/$index.m3u8';
    }
    _variants = merged;
    return _HttpResult(HttpStatus.ok, lines.join('\n'));
  }

  Future<_HttpResult> _media(int index) async {
    final variant = _variants[index];
    final stopwatch = Stopwatch()..start();
    while (true) {
      final original = await _get(variant.uri);
      if (original.status != HttpStatus.ok) return original;

      final String? playlist;
      if (!playlistHasAds(original.body)) {
        if (_active != null) {
          _emit('ad_block_ad_finished', {'backup': _active});
          _active = null;
          _retryAt.clear();
        }
        if (DateTime.now().difference(_startedAt) >=
            const Duration(seconds: 5)) {
          _prefetchBackups();
        }
        playlist = _publish(index, 'original', original.body, variant.uri);
      } else {
        final backup = await _findCleanBackup(variant);
        if (backup != null) {
          final (playerType, match, body) = backup;
          if (_active != playerType) {
            _emit('ad_block_blocking', {
              'backup': playerType,
              'resolution': match.resolution,
            });
            _active = playerType;
          }
          playlist = _publish(index, 'backup:$playerType', body, match.uri);
        } else {
          if (_active != '') {
            _emit('ad_block_holding', {'resolution': variant.resolution});
            _active = '';
          }
          // Drops the ad segments; whatever is live in there still plays.
          playlist = _publish(index, 'original', original.body, variant.uri);
        }
      }
      if (playlist != null) return _HttpResult(HttpStatus.ok, playlist);
      if (_closed || stopwatch.elapsed >= startupSearchBudget) {
        return const _HttpResult(HttpStatus.serviceUnavailable, '');
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  String? _publish(int index, String source, String playlist, Uri baseUri) =>
      _timeline.publish(
        variantKey: '$index',
        source: source,
        playlist: playlist,
        baseUri: baseUri,
      );

  Future<(String, HlsVariant, String)?> _findCleanBackup(
    HlsVariant target,
  ) async {
    final candidates = _candidates();
    for (final playerType in candidates) {
      final backup = _backups[playerType];
      if (backup == null || !backup.isFresh) continue;
      final found = await _tryBackup(playerType, backup, target);
      if (found != null) return found;
    }

    // Ask for all remaining sessions at once and take the first ad-free one.
    // The low-resolution session only wins when none of the others is clean.
    final missing = candidates
        .where((type) => !_isWaiting(type) && _backups[type]?.isFresh != true)
        .toList();
    if (missing.isEmpty) return null;
    final result = Completer<(String, HlsVariant, String)?>();
    (String, HlsVariant, String)? lowResolution;
    var pending = missing.length;
    void finish() {
      if (!result.isCompleted) result.complete(lowResolution);
    }

    for (final playerType in missing) {
      unawaited(() async {
        final backup = await _loadBackup(playerType);
        final found = backup == null
            ? null
            : await _tryBackup(playerType, backup, target);
        if (found != null) {
          if (playerType == 'autoplay') {
            lowResolution = found;
          } else if (!result.isCompleted) {
            result.complete(found);
          }
        }
        if (--pending == 0) finish();
      }());
    }
    // Slow sessions keep loading and are used by the next playlist request.
    final timer = Timer(backupSearchBudget, finish);
    final found = await result.future;
    timer.cancel();
    return found;
  }

  /// Best guesses first: what is playing now, then what worked last. The
  /// 360p-only autoplay session is always the last resort.
  List<String> _candidates() {
    final active = _active == 'autoplay' ? null : _active;
    return {
      if (active != null && active.isNotEmpty) active,
      ?_lastGood,
      ...backupPlayerTypes,
    }.where((type) => !_isWaiting(type)).toList();
  }

  bool _isWaiting(String playerType) =>
      _retryAt[playerType]?.isAfter(DateTime.now()) ?? false;

  Future<(String, HlsVariant, String)?> _tryBackup(
    String playerType,
    _Backup backup,
    HlsVariant target,
  ) async {
    final match = matchHlsVariant(target, backup.variants);
    if (match == null) return null;
    String? body;
    try {
      final result = await _get(match.uri);
      if (result.status == HttpStatus.ok) body = result.body;
    } catch (_) {
      // Treated like a failed playlist below.
    }
    if (body == null || playlistHasAds(body)) {
      _backups.remove(playerType);
      if (body == null || backup.wasClean) {
        // It worked before, so a new session is likely to work again.
        unawaited(_loadBackup(playerType));
      } else {
        _retryAt[playerType] = DateTime.now().add(const Duration(seconds: 3));
      }
      return null;
    }
    backup.wasClean = true;
    if (playerType != 'autoplay') _lastGood = playerType;
    return (playerType, match, body);
  }

  Future<_Backup?> _loadBackup(String playerType) =>
      _loading[playerType] ??= () async {
        try {
          final url = await backupMasterUrl(playerType);
          if (url != null) {
            final result = await _get(url);
            final variants = result.status == HttpStatus.ok
                ? parseHlsVariants(result.body, url)
                : const <HlsVariant>[];
            if (variants.isNotEmpty) {
              return _backups[playerType] = _Backup(variants);
            }
          }
        } catch (_) {
          // Retried after the delay below.
        } finally {
          _loading.remove(playerType);
        }
        _retryAt[playerType] = DateTime.now().add(const Duration(seconds: 2));
        return null;
      }();

  /// Keeps two sessions ready so an ad can be replaced on the very first
  /// playlist that contains it.
  void _prefetchBackups() {
    for (final playerType
        in _candidates().where((type) => type != 'autoplay').take(2)) {
      final backup = _backups[playerType];
      if (backup == null ||
          DateTime.now().difference(backup.createdAt) >=
              const Duration(minutes: 8)) {
        unawaited(_loadBackup(playerType));
      }
    }
  }

  Future<_HttpResult> _get(Uri url) async {
    final request = await _client.getUrl(url);
    headers.forEach(request.headers.set);
    final response = await request.close().timeout(const Duration(seconds: 8));
    final body = await response
        .transform(utf8.decoder)
        .join()
        .timeout(const Duration(seconds: 8));
    return _HttpResult(response.statusCode, body);
  }

  void _emit(String event, [Map<String, Object?> details = const {}]) =>
      onEvent?.call(event, details);

  static String _randomPath() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
