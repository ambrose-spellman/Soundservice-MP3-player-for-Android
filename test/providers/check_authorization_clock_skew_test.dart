// Regression test for AuthManager.checkAuthorization() misclassifying a
// clock-skew / TLS-certificate failure as "no internet connection".
//
// Bug report: a user with a wrong system clock on their PC pressed "Запустить
// плеер" after entering a valid auth code and saw "Ошибка: Нет подключения к
// интернету" — misleading, since internet actually worked. Root cause: a
// wrong system clock makes TLS certificate validation fail during the HTTPS
// handshake (certs are checked against system time), so Dio surfaces a
// DioExceptionType.unknown wrapping a HandshakeException. ApiService.getToken()
// wraps that into a generic
// NetworkException('Ошибка сети: ${e.error?.toString() ?? e.message ?? ...}'),
// whose toString() contains "Ошибка сети" — which used to be caught by
// checkAuthorization()'s generic SocketException/connection/network branch,
// producing the misleading "no internet" toast with no mention of the real
// cause (bad system clock).
//
// The fix adds a new branch in checkAuthorization() that matches
// "HandshakeException"/"CERTIFICATE"/"certificate" in the error's toString()
// *before* the generic network branch is checked, and reports a clock-skew
// specific message instead. This test locks that branch order in, and also
// re-verifies the surrounding branches (invalid code, genuine network error)
// still classify correctly — proving the new branch didn't shadow or reorder
// anything.
//
// ScheduleService/CommercialService are mocked via mocktail (concrete-class
// boundary mocking, per this repo's convention — see
// refresh_downloaded_tracks_test.dart / add_to_blacklist_gate_test.dart)
// rather than constructed for real: ScheduleService builds its own internal
// ApiService with a real Dio and no injection seam, so there is no way to
// force a real getToken() call to fail with a specific error without hitting
// the network. Mocking ApiService.getToken() directly to throw the exact
// exception shape ApiService produces for each case (mirroring
// get_token_status_classification_test.dart's status-classification
// coverage) exercises the real checkAuthorization() classification logic
// without any network/DB/native audio I/O. This does NOT cover the real TLS
// handshake itself, or ApiService's own DioException → NetworkException
// wrapping (that boundary is what get_token_status_classification_test.dart
// and manual QA with a skewed system clock cover).

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sound_service/exceptions/api_exceptions.dart';
import 'package:sound_service/providers/managers/auth_manager.dart';
import 'package:sound_service/providers/managers/loading_state_manager.dart';
import 'package:sound_service/services/api_service.dart';
import 'package:sound_service/services/commercial_service.dart';
import 'package:sound_service/services/schedule_service.dart';

class _MockScheduleService extends Mock implements ScheduleService {}

class _MockCommercialService extends Mock implements CommercialService {}

class _MockApiService extends Mock implements ApiService {}

void main() {
  late _MockScheduleService scheduleService;
  late _MockCommercialService commercialService;
  late _MockApiService apiService;
  late LoadingStateManager loadingState;
  late AuthManager authManager;

  setUp(() {
    scheduleService = _MockScheduleService();
    commercialService = _MockCommercialService();
    apiService = _MockApiService();

    when(() => scheduleService.apiService).thenReturn(apiService);

    loadingState = LoadingStateManager(scheduleService, () {});
    authManager = AuthManager(
      scheduleService: scheduleService,
      commercialService: commercialService,
      loadingState: loadingState,
      notifyListeners: () {},
    );
  });

  group('checkAuthorization — clock-skew / certificate branch', () {
    test(
      'HandshakeException (as wrapped by ApiService.getToken) → clock-skew message, not "no internet"',
      () async {
        // Mirrors exactly what ApiService.getToken() produces for a
        // DioExceptionType.unknown caused by a real HandshakeException
        // during the TLS handshake (see api_service.dart line ~179).
        when(() => apiService.getToken(any())).thenThrow(
          NetworkException(
            'Ошибка сети: HandshakeException: Handshake error in client '
            '(OS Error: CERTIFICATE_VERIFY_FAILED: certificate has expired'
            '(handshake.cc:393))',
          ),
        );

        final result = await authManager.checkAuthorization('ABCD1234');

        expect(result, isFalse);
        expect(
          loadingState.errorMessage,
          'Некорректные дата и время на устройстве. Проверьте системные '
          'часы и повторите попытку',
        );
        expect(loadingState.isCodeError, isFalse);
      },
    );

    test(
      'bare CERTIFICATE_VERIFY_FAILED text also routes to the clock-skew message',
      () async {
        when(() => apiService.getToken(any())).thenThrow(
          NetworkException('Ошибка сети: CERTIFICATE_VERIFY_FAILED'),
        );

        final result = await authManager.checkAuthorization('ABCD1234');

        expect(result, isFalse);
        expect(
          loadingState.errorMessage,
          'Некорректные дата и время на устройстве. Проверьте системные '
          'часы и повторите попытку',
        );
      },
    );
  });

  group('checkAuthorization — unaffected branches still classify correctly', () {
    test('genuine SocketException still produces the "no internet" message', () async {
      when(() => apiService.getToken(any())).thenThrow(
        NetworkException('Ошибка сети: SocketException: Failed host lookup'),
      );

      final result = await authManager.checkAuthorization('ABCD1234');

      expect(result, isFalse);
      expect(
        loadingState.errorMessage,
        'Нет подключения к интернету. Проверьте соединение',
      );
      expect(loadingState.isCodeError, isFalse);
    });

    test('invalid code (UnauthorizedException/401) still produces the code-error message', () async {
      when(() => apiService.getToken(any())).thenThrow(
        UnauthorizedException(
          'Неверный код доступа или организация деактивирована',
          statusCode: 401,
        ),
      );

      final result = await authManager.checkAuthorization('WRONGCODE');

      expect(result, isFalse);
      expect(
        loadingState.errorMessage,
        'Вероятнее всего, вы перепутали букву или цифру',
      );
      expect(loadingState.isCodeError, isTrue);
    });

    test('timeout still produces the timeout message (checked before the clock-skew branch)', () async {
      // ApiService.getToken()'s own timeout NetworkException message is
      // entirely in Russian ("Тайм-аут подключения к серверу") and does not
      // actually contain the English "timeout"/"TimeoutException" substrings
      // this branch matches on — that mismatch predates this fix and is out
      // of scope here. Using exceptions/api_exceptions.dart's TimeoutException
      // (toString() == "TimeoutException: ...") exercises this branch as
      // written, proving it still fires before the new clock-skew branch.
      when(() => apiService.getToken(any())).thenThrow(
        TimeoutException('Тайм-аут подключения к серверу'),
      );

      final result = await authManager.checkAuthorization('ABCD1234');

      expect(result, isFalse);
      expect(
        loadingState.errorMessage,
        'Превышено время ожидания. Проверьте интернет соединение',
      );
    });

    test('successful getToken still returns true and sets no error', () async {
      when(() => apiService.getToken(any())).thenAnswer((_) async => 'tok123');
      when(() => apiService.setToken(any())).thenReturn(null);

      final result = await authManager.checkAuthorization('ABCD1234');

      expect(result, isTrue);
      expect(authManager.token, 'tok123');
      expect(loadingState.errorMessage, isNull);
    });
  });
}
