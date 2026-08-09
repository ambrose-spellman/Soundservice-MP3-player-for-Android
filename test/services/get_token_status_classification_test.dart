// Regression test for ApiService.getToken() misclassifying a rejected auth
// code as a network error.
//
// A user entered a wrong code, saw the "Проверяем плейлисты..." loading
// screen, then got bounced back to the auth screen with a "Нет подключения
// к интернету" TOAST instead of the inline "неверный код" text under the
// code input. Root cause: getToken()'s DioException handler only
// special-cased HTTP 401 as an invalid-code UnauthorizedException; any other
// 4xx status (the server can also reject with 403/404 — see
// ApiService._checkAuthorizationStatus(), which already treats
// 401/403/404 as "invalid code" everywhere else in this file) fell through
// to the generic NetworkException fallback, whose message contains "Ошибка
// сети" — auth_manager.dart's error classifier matches that substring
// before ever checking for a code-specific message, so it renders the
// generic "no internet" toast instead of the inline validation error.

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/exceptions/api_exceptions.dart';
import 'package:sound_service/services/api_service.dart';

class _MockHttpClientAdapter extends Mock implements HttpClientAdapter {}

class _FakeRequestOptions extends Fake implements RequestOptions {}

void main() {
  late _MockHttpClientAdapter adapter;
  late ApiService api;

  setUpAll(() {
    registerFallbackValue(_FakeRequestOptions());
  });

  setUp(() {
    adapter = _MockHttpClientAdapter();
    final dio = Dio()..httpClientAdapter = adapter;
    api = ApiService(dio: dio);
  });

  ResponseBody statusResponse(int status) => ResponseBody.fromString(
        '{"error":"rejected"}',
        status,
        headers: {
          Headers.contentTypeHeader: [Headers.jsonContentType],
        },
      );

  group('getToken status classification', () {
    test('401 throws UnauthorizedException (not NetworkException)', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(401));

      await expectLater(
        api.getToken('WRONGCODE'),
        throwsA(isA<UnauthorizedException>()),
      );
    });

    test('403 throws UnauthorizedException, not a generic network error', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(403));

      await expectLater(
        api.getToken('WRONGCODE'),
        throwsA(isA<UnauthorizedException>()),
      );
    });

    test('404 throws UnauthorizedException, not a generic network error', () async {
      when(() => adapter.fetch(any(), any(), any()))
          .thenAnswer((_) async => statusResponse(404));

      await expectLater(
        api.getToken('WRONGCODE'),
        throwsA(isA<UnauthorizedException>()),
      );
    });
  });
}
