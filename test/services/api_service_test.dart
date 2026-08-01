// Regression tests for the ban_song / current_song / current_commercial /
// channel content-type bug.
//
// Server swagger declares these as {in: formData, name: id|status} — no
// "code" parameter. The client used to send a JSON body with an extra
// "code" field, which a form-data-parsing server (request.form) reads as
// an empty id/status: the ban silently never applies, current_song/
// current_commercial never register, and the "on air" dot never flips.
// Auth already travels on every request via the global X-Auth-Token header
// (ApiService.setToken), so these calls need nothing beyond the documented
// form field.
//
// These tests intercept at the HttpClientAdapter level (below Dio's request
// pipeline) and assert on the literal RequestOptions Dio would send.

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/services/api_service.dart';

class _MockHttpClientAdapter extends Mock implements HttpClientAdapter {}

class _FakeRequestOptions extends Fake implements RequestOptions {}

void main() {
  late _MockHttpClientAdapter adapter;
  late ApiService api;
  late RequestOptions captured;

  setUpAll(() {
    registerFallbackValue(_FakeRequestOptions());
  });

  setUp(() {
    adapter = _MockHttpClientAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    api = ApiService(dio: dio);

    when(() => adapter.fetch(any(), any(), any())).thenAnswer((invocation) async {
      captured = invocation.positionalArguments[0] as RequestOptions;
      return ResponseBody.fromString(
        '{}',
        201,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );
    });
  });

  group('banSong', () {
    test('sends id as x-www-form-urlencoded, no code field in body', () async {
      await api.banSong(123, 'ORG-CODE');

      expect(captured.path, 'https://soundservice.me/api/v1/schedule/ban_song');
      expect(captured.method, 'POST');
      expect(captured.contentType, Headers.formUrlEncodedContentType);
      expect(captured.data, {'id': 123});
      expect((captured.data as Map).containsKey('code'), isFalse,
          reason: 'code must not be embedded in the body — auth already '
              'travels via the global X-Auth-Token header');
    });

    test('empty authCode throws without sending a request', () async {
      expect(() => api.banSong(1, ''), throwsException);
      verifyNever(() => adapter.fetch(any(), any(), any()));
    });
  });

  group('sendCurrentSong', () {
    test('sends id as x-www-form-urlencoded, no code field', () async {
      await api.sendCurrentSong(456, 'ORG-CODE');

      expect(captured.path, 'https://soundservice.me/api/v1/schedule/current_song');
      expect(captured.contentType, Headers.formUrlEncodedContentType);
      expect(captured.data, {'id': 456});
      expect((captured.data as Map).containsKey('code'), isFalse);
    });

    test('empty authCode is a no-op (no request sent)', () async {
      await api.sendCurrentSong(1, '');
      verifyNever(() => adapter.fetch(any(), any(), any()));
    });
  });

  group('sendCurrentCommercial', () {
    test('sends id as x-www-form-urlencoded, no code field', () async {
      await api.sendCurrentCommercial(789, 'ORG-CODE');

      expect(captured.path,
          'https://soundservice.me/api/v1/schedule/current_commercial');
      expect(captured.contentType, Headers.formUrlEncodedContentType);
      expect(captured.data, {'id': 789});
      expect((captured.data as Map).containsKey('code'), isFalse);
    });
  });

  group('sendChannelStatus', () {
    test('sends status as x-www-form-urlencoded, no code field', () async {
      await api.sendChannelStatus('active', 'ORG-CODE');

      expect(captured.path, 'https://soundservice.me/api/v1/schedule/channel');
      expect(captured.method, 'PATCH');
      expect(captured.contentType, Headers.formUrlEncodedContentType);
      expect(captured.data, {'status': 'active'});
      expect((captured.data as Map).containsKey('code'), isFalse);
    });

    test('empty authCode is a no-op (no request sent)', () async {
      await api.sendChannelStatus('inactive', '');
      verifyNever(() => adapter.fetch(any(), any(), any()));
    });
  });
}
