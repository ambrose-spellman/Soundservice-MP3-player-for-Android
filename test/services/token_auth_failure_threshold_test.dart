// Regression tests for ApiService's consecutive-401 auto-logout threshold.
//
// sendChannelStatus/sendCurrentSong authenticate via X-Auth-Token; the
// server revokes the previous token the moment a second device logs in
// with the same code. api_service.dart counts consecutive 401/403 on these
// two token-based endpoints (GET /schedule/playlists uses ?code= and never
// sees this) and fires onUnauthorized once the threshold is reached — see
// _recordTokenAuthResult. The threshold was lowered from 3 to 1 by product
// decision: detecting "logged in elsewhere" fast matters more than
// tolerating a rare spurious 401. This locks that in and guards against it
// silently drifting back up.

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

  ResponseBody unauthorizedResponse() => ResponseBody.fromString(
        '{"error":"Unauthorized"}',
        401,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  ResponseBody okResponse() => ResponseBody.fromString(
        '{}',
        200,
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

  group('token auth failure threshold', () {
    test('a single 401 on sendChannelStatus triggers onUnauthorized immediately', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => unauthorizedResponse());

      await api.sendChannelStatus('active', 'ORG-CODE');

      expect(unauthorizedCallCount, 1,
          reason: 'threshold is 1 — must not wait for a sustained series '
              'before logging out a device that lost its token');
    });

    test('a single 401 on sendCurrentSong triggers onUnauthorized immediately', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => unauthorizedResponse());

      await api.sendCurrentSong(42, 'ORG-CODE');

      expect(unauthorizedCallCount, 1);
    });

    test('a successful call never triggers onUnauthorized', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => okResponse());

      await api.sendChannelStatus('active', 'ORG-CODE');
      await api.sendCurrentSong(42, 'ORG-CODE');

      expect(unauthorizedCallCount, 0);
    });
  });
}
