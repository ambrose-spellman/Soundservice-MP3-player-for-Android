import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../services/schedule_service.dart' hide debugPrint;
import '../../services/commercial_service.dart';
import '../../services/auth_backup_service.dart';
import '../../models/playlist.dart';
import 'loading_state_manager.dart';

/// Manages authentication state and authorization flow.
///
/// Extracted from AppProvider to isolate auth-specific logic.
/// Handles unauthorized responses, automatic logout, and code validation.
class AuthManager {
  final ScheduleService _scheduleService;
  final CommercialService _commercialService;
  final LoadingStateManager _loadingState;
  final VoidCallback _notifyListeners;

  // ── Auth state (owned by AuthManager) ──
  bool isAuthorized = false;
  String? authCode;

  /// Токен, полученный после POST /schedule/tokens.
  /// Устанавливается при каждой успешной авторизации.
  String? token;

  AuthManager({
    required ScheduleService scheduleService,
    required CommercialService commercialService,
    required LoadingStateManager loadingState,
    required VoidCallback notifyListeners,
  })  : _scheduleService = scheduleService,
        _commercialService = commercialService,
        _loadingState = loadingState,
        _notifyListeners = notifyListeners;

  /// Настройка централизованной обработки UnauthorizedException
  void setupUnauthorizedHandler({
    required Future<void> Function() performLogout,
  }) {
    final apiService = _scheduleService.apiService;
    apiService.onUnauthorized = () {
      debugPrint(
        '[AppProvider] Unauthorized access detected - performing automatic logout',
      );
      performLogout();
    };
  }

  /// Автоматический logout при получении 401/403/404
  Future<void> performAutomaticLogout({
    required List<Function()> cancelTimers,
    required void Function(List<Playlist>) setPlaylists,
    required void Function(Playlist?) setCurrentPlaylist,
  }) async {
    debugPrint(
      '[AppProvider] Performing automatic logout due to unauthorized access',
    );

    try {
      await _scheduleService.logout();
      _scheduleService.cacheService.stopBackgroundDownload();
      await _commercialService.clearCache();

      isAuthorized = false;
      authCode = null;
      setPlaylists([]);
      setCurrentPlaylist(null);

      for (final cancel in cancelTimers) {
        cancel();
      }

      _loadingState.clearError();

      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');
      await prefs.remove('auth_token');
      await prefs.remove('point_name');
      await prefs.remove('org_address');
      // ВАЖНО: AppProvider.initialize() восстанавливает код из
      // AuthBackupService, если его нет в prefs (защита от битого
      // shared_preferences.json) — без очистки backup здесь настоящий
      // логаут "вход с другого устройства" на следующем запуске тихо
      // откатился бы обратно на старый (уже отозванный) код.
      await AuthBackupService.clear();

      // Очищаем токен из ApiService
      token = null;
      _scheduleService.apiService.setToken(null);

      // Figma node 1:1189 "Вход с другого устройства" — отдельный тост, не
      // "неверный код" (isCodeError: false — без инлайн-текста/красной
      // обводки под SegmentedCodeInput, их коду ничего не мешало).
      _loadingState.setError(
        'Если это были не вы, сбросьте код в личном кабинете',
        title: 'Вход с другого устройства',
      );

      _notifyListeners();

      debugPrint('[AppProvider] Automatic logout completed');
    } catch (e) {
      debugPrint('[AppProvider] Error during automatic logout: $e');
      _loadingState.setError('Ошибка при выходе из системы');
    }
  }

  /// Авторизация по коду через новый токен-endpoint.
  /// POST /schedule/tokens → получает токен → устанавливает в ApiService.
  /// Возвращает true при успехе; токен доступен через [token].
  Future<bool> checkAuthorization(String code) async {
    try {
      debugPrint('[AppProvider] Requesting token for code: $code');

      _loadingState.clearError();
      _notifyListeners();

      final apiService = _scheduleService.apiService;
      final receivedToken = await apiService.getToken(code);

      // Устанавливаем токен глобально — все последующие запросы будут его использовать
      apiService.setToken(receivedToken);
      token = receivedToken;

      debugPrint('[AppProvider] Authorization successful, token received');
      return true;
    } catch (e) {
      debugPrint('[AppProvider] Authorization failed: $e');

      String errorMessage;
      // true только для реально неверного кода (Figma node 74:934) — эта
      // ветка дублируется инлайн-текстом под SegmentedCodeInput на
      // AuthScreen, остальные (таймаут/сеть/сервер/неизвестная) — только тост.
      bool isCodeError = false;

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('деактивирована') ||
          e.toString().contains('401') ||
          e.toString().contains('Unauthorized')) {
        errorMessage = 'Вероятнее всего, вы перепутали букву или цифру';
        isCodeError = true;
        debugPrint('[AppProvider] Invalid code detected');
      } else if (e.toString().contains('timeout') ||
          e.toString().contains('TimeoutException') ||
          e.toString().contains('connection timeout') ||
          // ApiService.getToken() сам бросает тайм-ауты уже по-русски
          // ("Тайм-аут подключения к серверу" / "Тайм-аут получения
          // данных от сервера") — без этой проверки они не match'ились ни
          // одной из английских подстрок выше и проваливались в generic
          // "Ошибка авторизации" в самом низу вместо текста про тайм-аут.
          e.toString().contains('Тайм-аут')) {
        errorMessage =
            'Превышено время ожидания. Проверьте интернет соединение';
        debugPrint('[AppProvider] Timeout error detected');
      } else if (e.toString().contains('HandshakeException') ||
          e.toString().contains('CERTIFICATE') ||
          e.toString().contains('certificate')) {
        // TLS-рукопожатие проверяет срок действия сертификата сервера по
        // системным дате/времени устройства — если часы сильно сбиты,
        // handshake падает с CERTIFICATE_VERIFY_FAILED ещё до того, как
        // запрос вообще уходит на сервер. ApiService заворачивает это в
        // общий NetworkException("Ошибка сети: ..."), который без этой
        // ветки попал бы в generic "нет подключения" ниже — реальная
        // причина (неверные часы, а не отсутствие интернета) терялась.
        errorMessage =
            'Некорректные дата и время на устройстве. Проверьте системные '
            'часы и повторите попытку';
        debugPrint('[AppProvider] Clock-skew / certificate validation error detected');
      } else if (e.toString().contains('SocketException') ||
          e.toString().contains('connection') ||
          e.toString().contains('network') ||
          e.toString().contains('Ошибка сети')) {
        errorMessage = 'Нет подключения к интернету. Проверьте соединение';
        debugPrint('[AppProvider] Network error detected');
      } else if (e.toString().contains('500') ||
          e.toString().contains('Internal Server Error')) {
        errorMessage = 'Ошибка сервера. Попробуйте позже';
        debugPrint('[AppProvider] Server error detected');
      } else {
        errorMessage = 'Ошибка авторизации. Проверьте код и соединение';
        debugPrint('[AppProvider] Unknown error: $e');
      }

      _loadingState.setError(errorMessage, isCodeError: isCodeError);

      return false;
    }
  }
}
