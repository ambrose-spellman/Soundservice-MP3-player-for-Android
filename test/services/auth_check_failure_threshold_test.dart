// Regression tests for ApiService._checkAuthorizationStatus — the auth
// check used by getPlaylists/getSettings/getSongIsRandomSetting, which are
// polled every minute in the background by ScheduleService.
//
// This used to fire onUnauthorized on the very first 401, 403, OR 404 with
// no confirmation at all — unlike the token-based endpoints (sendChannelStatus/
// sendCurrentSong), which already required a sustained failure via
// _recordTokenAuthResult. A single transient proxy/server hiccup during the
// periodic poll (most likely under load, e.g. while several playlists are
// downloading in parallel) would wipe the whole session and force the user
// to re-enter their code — "выкинуло из кабинета" while nothing in the log
// pointed at a real 401 on the token endpoints.
//
// Fixed by: dropping 404 (never a real auth signal — "endpoint not found",
// not "revoked") and 403 from the trigger set, and requiring 2 consecutive
// 401s (mirroring _recordTokenAuthResult's pattern) before calling
// onUnauthorized. A real revoked token fails on every subsequent poll for
// hours; a one-off blip does not.

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/services/api_service.dart';

class _MockHttpClientAdapter extends Mock implements HttpClientAdapter {}

class _FakeRequestOptions extends Fake implements RequestOptions {}

void main() {
  late _MockHttpClientAdapter adapter;
  late ApiService api;
  late int unauthorizedCallCount;

  ResponseBody statusResponse(int code) => ResponseBody.fromString(
        code == 200 ? '{"playlists":[]}' : '{"error":"error"}',
        code,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  setUpAll(() {
    registerFallbackValue(_FakeRequestOptions());
  });

  setUp(() {
    adapter = _MockHttpClientAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    api = ApiService(dio: dio);
    unauthorizedCallCount = 0;
    api.onUnauthorized = () => unauthorizedCallCount++;
  });

  group('auth check failure threshold (getPlaylists)', () {
    test('a single 401 does NOT trigger onUnauthorized (needs 2 in a row)', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(401));

      await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));

      expect(unauthorizedCallCount, 0,
          reason: 'one 401 could be a transient blip — must not log out yet');
    });

    test('two consecutive 401s trigger onUnauthorized', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(401));

      await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));
      await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));

      expect(unauthorizedCallCount, 1);
    });

    test('a success between two 401s resets the counter (no logout)', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(401));
      await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));

      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(200));
      await api.getPlaylists('ORG-CODE');

      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(401));
      await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));

      expect(unauthorizedCallCount, 0,
          reason: 'the intervening 200 should reset the consecutive-failure count');
    });

    test('404 never triggers onUnauthorized, even repeatedly', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(404));

      for (var i = 0; i < 5; i++) {
        await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));
      }

      expect(unauthorizedCallCount, 0,
          reason: '404 means "endpoint not found", not "unauthorized" — '
              'must never be treated as a revoked-token signal');
    });

    test('403 never triggers onUnauthorized, even repeatedly', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(403));

      for (var i = 0; i < 5; i++) {
        await expectLater(api.getPlaylists('ORG-CODE'), throwsA(anything));
      }

      expect(unauthorizedCallCount, 0);
    });
  });
}
