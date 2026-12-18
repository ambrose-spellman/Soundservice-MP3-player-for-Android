// Фиксирует: сервер не видел, на какой версии работает точка (User-Agent
// был захардкожен как "SoundService/1.0"), поэтому лишний трафик и баги
// нельзя было привязать к версии плеера. Теперь каждый запрос к API несёт
// X-Player-Version и User-Agent с версией, в том числе запросы из ApiService,
// созданного раньше, чем main() узнал версию (поля сервисов).

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/services/api_service.dart';

class _MockHttpClientAdapter extends Mock implements HttpClientAdapter {}

class _FakeRequestOptions extends Fake implements RequestOptions {}

void main() {
  setUpAll(() => registerFallbackValue(_FakeRequestOptions()));
  tearDown(() => ApiService.appVersion = 'unknown');

  test('version set after ApiService was created still reaches the server',
      () async {
    final adapter = _MockHttpClientAdapter();
    late RequestOptions captured;
    when(() => adapter.fetch(any(), any(), any())).thenAnswer((inv) async {
      captured = inv.positionalArguments[0] as RequestOptions;
      return ResponseBody.fromString('{}', 201, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });
    });
    final api = ApiService(dio: Dio()..httpClientAdapter = adapter);

    ApiService.appVersion = '1.4.35';
    await api.sendCurrentSong(1, 'CODE');

    expect(captured.headers['X-Player-Version'], '1.4.35');
    expect(captured.headers['User-Agent'], ApiService.userAgent);
  });

  test('User-Agent format agreed with backend: flutter-<os>-<version>', () {
    expect(ApiService.buildUserAgent('windows', '1.4.35'), 'flutter-win-1.4.35');
    expect(ApiService.buildUserAgent('android', '1.4.35'),
        'flutter-android-1.4.35');
  });
}
