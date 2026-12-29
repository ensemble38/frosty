import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:frosty/apis/base_api_client.dart';
import 'package:frosty/constants.dart';
import 'package:frosty/models/playback_access_token.dart';
import 'package:frosty/models/playback_mode.dart';

class PlaylistProbeResult {
  final int? statusCode;
  final int variantCount;
  final String? error;

  const PlaylistProbeResult({
    required this.statusCode,
    required this.variantCount,
    this.error,
  });

  bool get succeeded =>
      statusCode != null && statusCode! >= 200 && statusCode! < 300;
}

/// Twitch GQL API client for fetching playback access tokens.
///
/// Uses the Twitch web client ID (not the app's registered client ID)
/// since the GQL endpoint requires it.
class TwitchGqlApi extends BaseApiClient {
  TwitchGqlApi(Dio dio) : super(dio, 'https://gql.twitch.tv');

  /// Browser-consistent User-Agent for playback-related requests. Twitch has
  /// rejected access-token requests with non-browser UAs before
  /// (streamlink#6574); sending one consistent with the web client ID and
  /// web session token avoids the obvious fingerprint mismatch.
  static const playbackUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';

  /// Headers for the HLS playlist/segment requests issued by the native
  /// player, mirroring what the web player sends to Usher/weaver.
  static const playbackHttpHeaders = <String, String>{
    'User-Agent': playbackUserAgent,
    'Referer': 'https://player.twitch.tv',
    'Origin': 'https://player.twitch.tv',
  };

  /// Fetches a playback access token for the given channel [login].
  ///
  /// When [authToken] is provided, the request is authenticated which may
  /// grant ad-free playback for subscribers and Turbo users.
  ///
  /// Uses the web client's persisted GQL query (smaller payload, blends in
  /// with regular web traffic); falls back to the inline query template if
  /// Twitch ever rotates the persisted-query hash.
  Future<PlaybackAccessToken> getPlaybackAccessToken({
    required String login,
    String? authToken,
    PlaybackMode mode = PlaybackMode.frosty,
    String? playerType,
    String? platform,
  }) async {
    final headers = <String, String>{
      'Client-ID': twitchGqlClientId,
      'User-Agent': playbackUserAgent,
      if (authToken != null) 'Authorization': 'OAuth $authToken',
    };

    final variables = {
      'isLive': true,
      'login': login,
      'isVod': false,
      'vodID': '',
      'playerType': playerType ?? mode.playerType,
      'platform': platform ?? mode.platform,
    };

    Future<JsonMap> query(Map<String, Object> body) =>
        post<JsonMap>('/gql', data: body, headers: headers);

    final response = await query({
      'operationName': 'PlaybackAccessToken',
      'extensions': {
        'persistedQuery': {
          'version': 1,
          // Stable for years; used by the web player and streamlink.
          'sha256Hash': 'ed230aa1e33e07eebb8928504583da78a5173989fadfb1ac94be06a04f3cdbe9',
        },
      },
      'variables': variables,
    });

    // PersistedQueryNotFound (or similar) comes back as a 200 with an
    // errors array — retry once with the inline template before failing.
    if (response['errors'] != null && response['data'] == null) {
      debugPrint(
        'TwitchGqlApi: persisted query failed (${response['errors']}), '
        'falling back to inline template',
      );
      return PlaybackAccessToken.fromGqlResponse(
        await query({
          'operationName': 'PlaybackAccessToken_Template',
          'query': 'query PlaybackAccessToken_Template(\$login: String!, \$isLive: Boolean!, \$vodID: ID!, \$isVod: Boolean!, \$playerType: String!, \$platform: String!) { streamPlaybackAccessToken(channelName: \$login, params: {platform: \$platform, playerBackend: "mediaplayer", playerType: \$playerType}) @include(if: \$isLive) { value signature __typename } videoPlaybackAccessToken(id: \$vodID, params: {platform: \$platform, playerBackend: "mediaplayer", playerType: \$playerType}) @include(if: \$isVod) { value signature __typename } }',
          'variables': variables,
        }),
      );
    }

    return PlaybackAccessToken.fromGqlResponse(response);
  }

  /// Builds the HLS stream URL for the given channel [login] and [token].
  String buildHlsUrl({
    required String login,
    required PlaybackAccessToken token,
    PlaybackMode mode = PlaybackMode.frosty,
    int? randomValue,
    String? sessionId,
  }) {
    final random = randomValue ?? Random().nextInt(999999);
    final encodedToken = Uri.encodeComponent(token.value);

    if (mode == PlaybackMode.s0undFull) {
      return 'https://usher.ttvnw.net${mode.usherPath}$login.m3u8'
          '?player=twitchweb'
          '&token=$encodedToken'
          '&sig=${token.signature}'
          '&allow_audio_only=true'
          '&allow_source=true'
          '&playlist_include_framerate=true'
          '&type=any'
          '&p=$random';
    }

    // Usher v2 — what the web player and streamlink use today. Same query
    // params and token; the multivariant playlist is standards-compliant
    // (EXT-X-SESSION-DATA + STREAM-INF only, no EXT-X-MEDIA/TWITCH-INFO).
    return 'https://usher.ttvnw.net${mode.usherPath}$login.m3u8'
        '?sig=${token.signature}'
        '&token=$encodedToken'
        '&allow_source=true'
        '&allow_audio_only=true'
        '&fast_bread=true'
        // H.264 only: every playback session offers it, so an ad-free
        // replacement for the selected quality always exists.
        '&supported_codecs=h264'
        '&reassignments_supported=true'
        '&platform=web'
        '&player_backend=mediaplayer'
        '&play_session_id=${sessionId ?? _randomSessionId()}'
        '&playlist_include_framerate=true'
        '&p=$random';
  }

  /// Fetches the master playlist once so diagnostics can report the actual
  /// HTTP status and variant count before handing the same URL to the player.
  /// A separate client is intentional: the app-wide debug interceptor prints
  /// full URLs, which would expose the playback token and signature.
  Future<PlaylistProbeResult> probeMasterPlaylist(String url) async {
    final client = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 15),
        validateStatus: (_) => true,
      ),
    );
    try {
      final response = await client.get<String>(
        url,
        options: Options(
          headers: playbackHttpHeaders,
          responseType: ResponseType.plain,
        ),
      );
      final body = response.data ?? '';
      return PlaylistProbeResult(
        statusCode: response.statusCode,
        variantCount: RegExp(
          r'^#EXT-X-STREAM-INF:',
          multiLine: true,
        ).allMatches(body).length,
        error: response.statusCode != null && response.statusCode! >= 400
            ? 'HTTP ${response.statusCode}'
            : null,
      );
    } catch (error) {
      return PlaylistProbeResult(
        statusCode: error is DioException ? error.response?.statusCode : null,
        variantCount: 0,
        error: error.runtimeType.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  /// 32-char hex play-session id, matching the web client and streamlink. Sent
  /// to Usher to identify the playback session; Usher tolerates its absence
  /// today but has historically tightened required params.
  String _randomSessionId() {
    final random = Random();
    final buffer = StringBuffer();
    for (var i = 0; i < 32; i++) {
      buffer.write(random.nextInt(16).toRadixString(16));
    }
    return buffer.toString();
  }
}
