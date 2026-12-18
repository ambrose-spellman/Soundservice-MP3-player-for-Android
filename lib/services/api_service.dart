import 'dart:convert';
import 'dart:io' show HttpDate, Platform;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import '../exceptions/api_exceptions.dart';

class ApiService {
  static const String baseUrl = 'https://soundservice.me/api/v1';
  final Dio _dio;

  /// Callback для обработки неавторизованного доступа
  /// Вызывается при получении 401, 403, 404 от сервера
  Function()? onUnauthorized;

  // ── Устойчивый 401 на token-based запросах (channel status / current song) ──
  //
  // GET /schedule/playlists аутентифицируется через ?code= в query — сервер
  // его, судя по всему, никогда не отзывает, поэтому единичный "вход с
  // другого устройства" через _checkAuthorizationStatus там не виден вообще
  // (проверено по логам: playlists отвечал 200 непрерывно часами, пока
  // channel-status/current-song с тем же X-Auth-Token стабильно получали 401).
  // sendChannelStatus/sendCurrentSong используют токен и раньше намеренно
  // игнорировали 401/403 ("чтобы случайные сбои не будили logout") — но по
  // логам разовые сбои и реальный отзыв токена выглядят по-разному: реальный
  // отзыв держится на КАЖДОМ вызове подряд часами, разовый сбой — нет.
  // Порог был 3 (не логаутить на случайном шуме), но по решению продукта
  // логаут при входе с другого устройства важнее скорости, чем защита от
  // редкого ложного срабатывания — снижен до 1: логаутим на первом же 401.
  int _consecutiveTokenAuthFailures = 0;
  static const _tokenAuthFailureThreshold = 1;

  void _recordTokenAuthResult({required bool unauthorized}) {
    if (unauthorized) {
      _consecutiveTokenAuthFailures++;
      debugPrint(
        '[ApiService] Token auth failure #$_consecutiveTokenAuthFailures/$_tokenAuthFailureThreshold',
      );
      if (_consecutiveTokenAuthFailures >= _tokenAuthFailureThreshold) {
        debugPrint(
          '[ApiService] Sustained token auth failure — triggering onUnauthorized '
          '(вероятно, вход с другого устройства)',
        );
        _consecutiveTokenAuthFailures = 0;
        onUnauthorized?.call();
      }
    } else if (_consecutiveTokenAuthFailures > 0) {
      debugPrint('[ApiService] Token auth recovered, resetting failure counter');
      _consecutiveTokenAuthFailures = 0;
    }
  }

  /// Вызывается на КАЖДЫЙ успешный или неуспешный HTTP-ответ, если сервер
  /// прислал заголовок Date. Источник синхронизации времени вместо NTP —
  /// см. ScheduleService._onServerDateReceived(). HTTPS (в отличие от
  /// NTP/UDP-123) практически никогда не блокируется сетью/роутером, и этот
  /// заголовок приходит бесплатно на каждый уже происходящий запрос.
  void Function(DateTime serverUtc)? onServerDate;

  /// Вызывается, когда ЛЮБОЙ HTTPS-запрос падает на проверке TLS-сертификата
  /// (HandshakeException/CERTIFICATE_VERIFY_FAILED) — почти всегда означает,
  /// что системные дата/время устройства сильно разошлись с реальными (см.
  /// AuthManager.checkAuthorization — там та же классификация, но только
  /// для запроса логина). Раньше такие сбои в ФОНОВЫХ запросах (обновление
  /// расписания, отправка current_song и т.п.) просто тихо ретраились без
  /// единого сигнала пользователю. Повешен на общий interceptor ниже, а не
  /// на каждый из 8 отдельных `on DioException catch` в этом файле — так
  /// ловит все запросы разом, без риска забыть добавить в какой-то из них.
  Function()? onClockSkewDetected;

  void _detectClockSkew(DioException error) {
    final text = error.toString();
    if (text.contains('HandshakeException') ||
        text.contains('CERTIFICATE') ||
        text.contains('certificate')) {
      onClockSkewDetected?.call();
    }
  }

  /// Версия плеера (из pubspec), выставляется в main() до первых запросов.
  /// Сервер видит её в каждом запросе (X-Player-Version и User-Agent): без
  /// неё по логам сервера и бакета нельзя было понять, какая точка на какой
  /// версии, и откуда приходит лишний трафик.
  static String appVersion = 'unknown';

  /// User-Agent для API и для скачивания файлов из бакета — версия попадает
  /// в стандартные access-логи без настройки сервера.
  /// Формат согласован с бэкендом: `flutter-<os>-<версия>`, например
  /// flutter-win-1.4.35, flutter-android-1.4.35.
  static String get userAgent => buildUserAgent(Platform.operatingSystem, appVersion);

  static String buildUserAgent(String os, String version) =>
      'flutter-${os == 'windows' ? 'win' : os}-$version';

  /// [dio] — тестовый seam: позволяет подставить Dio с моком
  /// httpClientAdapter вместо реальной сети (см. test/services/api_service_test.dart).
  ApiService({Dio? dio}) : _dio = dio ?? Dio() {
    // Настройка таймаутов и параметров соединения
    _dio.options.connectTimeout = const Duration(seconds: 30);
    _dio.options.receiveTimeout = const Duration(seconds: 30);
    _dio.options.sendTimeout = const Duration(seconds: 30);

    // Настройка заголовков по умолчанию
    _dio.options.headers = {
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'Cache-Control': 'no-cache, no-store, must-revalidate',
      'Pragma': 'no-cache',
      'Expires': '0',
    };

    _dio.interceptors.add(
      InterceptorsWrapper(
        // В interceptor, а не в options.headers конструктора: ApiService
        // создаётся полями сервисов раньше, чем main() узнаёт версию.
        onRequest: (options, handler) {
          options.headers['User-Agent'] = userAgent;
          options.headers['X-Player-Version'] = appVersion;
          handler.next(options);
        },
        onResponse: (response, handler) {
          _captureServerDate(response.headers.value('date'));
          handler.next(response);
        },
        onError: (error, handler) {
          _captureServerDate(error.response?.headers.value('date'));
          _detectClockSkew(error);
          handler.next(error);
        },
      ),
    );
  }

  void _captureServerDate(String? dateHeader) {
    if (dateHeader == null || onServerDate == null) return;
    try {
      onServerDate!(HttpDate.parse(dateHeader));
    } catch (e) {
      debugPrint('[ApiService] Could not parse Date header "$dateHeader": $e');
    }
  }

  // ─────────────────────────────────────────────────────────────
  // Токен-авторизация
  // ─────────────────────────────────────────────────────────────

  /// Устанавливает токен авторизации в заголовки всех запросов.
  /// Передай null чтобы очистить токен (при logout).
  void setToken(String? token) {
    if (token != null) {
      _dio.options.headers['X-Auth-Token'] = token;
      debugPrint('[ApiService] Token set (${token.substring(0, 8)}...)');
    } else {
      _dio.options.headers.remove('X-Auth-Token');
      debugPrint('[ApiService] Token cleared');
    }
  }

  /// Авторизация по коду организации.
  /// POST /api/v1/schedule/tokens с заголовком X-Auth-Code.
  /// Возвращает токен при успехе, бросает [UnauthorizedException] при 401.
  Future<String> getToken(String code) async {
    try {
      debugPrint('[ApiService] POST /schedule/tokens');
      final response = await _dio.post(
        '$baseUrl/schedule/tokens',
        options: Options(
          headers: {
            'X-Auth-Code': code,
            'Content-Type': 'application/json',
          },
        ),
      );

      if (response.statusCode == 200 || response.statusCode == 201) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data as Map<String, dynamic>;
        } else {
          throw Exception('Некорректный формат ответа токена');
        }

        final token = data['token'];
        if (token is String && token.isNotEmpty) {
          debugPrint('[ApiService] Token received successfully');
          return token;
        }
        throw Exception('Токен не найден в ответе сервера');
      }

      if (response.statusCode == 401) {
        throw UnauthorizedException(
          'Неверный код доступа или организация деактивирована',
          statusCode: 401,
        );
      }

      throw Exception('Ошибка авторизации (статус: ${response.statusCode})');
    } on DioException catch (e) {
      final status = e.response?.statusCode;
      // Тот же набор статусов, что и _checkAuthorizationStatus() ниже
      // (401/403/404 — сервер ответил и явно отверг код доступа). Раньше
      // тут проверялся только 401 — код, отклонённый через 403/404, утекал
      // в generic NetworkException ниже и показывался пользователю как
      // "Нет подключения к интернету" вместо инлайновой ошибки под полем
      // ввода кода.
      if (status == 401 || status == 403 || status == 404) {
        throw UnauthorizedException(
          'Неверный код доступа или организация деактивирована',
          statusCode: status,
        );
      }
      if (e.type == DioExceptionType.connectionTimeout) {
        throw NetworkException('Тайм-аут подключения к серверу');
      } else if (e.type == DioExceptionType.receiveTimeout) {
        throw NetworkException('Тайм-аут получения данных от сервера');
      } else if (e.type == DioExceptionType.unknown) {
        throw NetworkException('Ошибка сети: ${e.error?.toString() ?? e.message ?? 'Неизвестная ошибка'}');
      }
      throw NetworkException('Ошибка сети: ${e.message ?? e.toString()}');
    }
  }

  /// Загружает настройки организации.
  /// GET /api/v1/schedule/settings с токеном из заголовков.
  /// Возвращает полный Map с полями org_name, org_address и др., или null при ошибке.
  Future<Map<String, dynamic>?> getSettings() async {
    try {
      debugPrint('[ApiService] GET /schedule/settings');
      final response = await _dio.get(
        '$baseUrl/schedule/settings',
        queryParameters: {'t': DateTime.now().millisecondsSinceEpoch},
      );

      _checkAuthorizationStatus(response.statusCode);

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data as Map<String, dynamic>;
        } else {
          return null;
        }
        return data;
      }
      return null;
    } on DioException catch (e) {
      _checkAuthorizationStatus(e.response?.statusCode);
      debugPrint('[ApiService] getSettings error: ${e.message}');
      return null;
    } catch (e) {
      if (e is UnauthorizedException) rethrow;
      debugPrint('[ApiService] getSettings error: $e');
      return null;
    }
  }

  /// Возвращает название точки/канала из настроек (поле name / channel_name / point_name).
  /// Возвращает null если поле не найдено или произошла ошибка.
  Future<String?> getPointName(String code) async {
    try {
      final response = await _dio.get(
        '$baseUrl/schedule/settings',
        queryParameters: {
          'code': code,
          't': DateTime.now().millisecondsSinceEpoch,
        },
      );

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data as Map<String, dynamic>;
        } else {
          return null;
        }

        debugPrint('[ApiService] settings response keys: ${data.keys.toList()}');

        // Пробуем несколько возможных названий поля
        for (final key in ['name', 'channel_name', 'point_name', 'shop_name', 'location_name', 'title']) {
          final value = data[key];
          if (value is String && value.isNotEmpty) {
            debugPrint('[ApiService] Point name found in "$key": $value');
            return value;
          }
        }
      }
      return null;
    } catch (e) {
      debugPrint('[ApiService] getPointName error: $e');
      return null;
    }
  }

  /// Загружает настройки воспроизведения с сервера
  /// Возвращает значение song_is_random, если доступно (иначе null)
  Future<bool?> getSongIsRandomSetting(String code) async {
    try {
      final response = await _dio.get(
        '$baseUrl/schedule/settings',
        queryParameters: {
          'code': code,
          't': DateTime.now().millisecondsSinceEpoch,
        },
      );

      // Централизованная проверка авторизации
      _checkAuthorizationStatus(response.statusCode);

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data;
        } else {
          throw Exception('Некорректный формат ответа настроек');
        }

        if (data['error'] != null && data['error'] == 'Unauthorized') {
          onUnauthorized?.call();
          throw UnauthorizedException(
            'Код доступа недействителен',
            statusCode: 401,
          );
        }

        if (data.containsKey('song_is_random')) {
          final value = data['song_is_random'];
          if (value is bool) return value;
          if (value is int) return value != 0;
          if (value is String) return value.toLowerCase() == 'true';
        }
        return null;
      }

      throw Exception(
        'Ошибка загрузки настроек (статус: ${response.statusCode})',
      );
    } on DioException catch (e) {
      _checkAuthorizationStatus(e.response?.statusCode);
      return null; // Не критично, вернем null и используем дефолт
    } catch (e) {
      return null;
    }
  }

  // ── Устойчивый 401 на периодических авторизационных проверках ──────────
  // (getPlaylists/getSettings/getSongIsRandomSetting, опрашиваются каждую
  // минуту фоновым таймером _playlistCheckTimer). Раньше логаутило на первом
  // же 401/403/404 без единого подтверждения — при кратковременном сбое
  // прокси/сервера (особенно вероятном во время параллельной докачки
  // нескольких плейлистов, создающей пиковую нагрузку) случайный единичный
  // ответ мгновенно выбивал клиента и требовал заново вводить код (баг:
  // клиента "выкинуло из кабинета" ровно в момент пиковой фоновой докачки,
  // лог обрывается без единой строки про 401 от sendChannelStatus/
  // sendCurrentSong — то есть это отдельный путь logout, не тот, что уже
  // защищён порогом в _recordTokenAuthResult ниже).
  // 404 убран из набора совсем — это "эндпоинт не найден" (типичный
  // побочный эффект деплоя/роутинга на сервере), а не признак отозванного
  // токена. Оставлен только 401, и логаут срабатывает после 2 подряд идущих
  // отказов — реальный отзыв токена держится на каждом вызове часами (см.
  // комментарий у _recordTokenAuthResult), разовый сбой — нет.
  int _consecutiveAuthCheckFailures = 0;
  static const _authCheckFailureThreshold = 2;

  /// Централизованная проверка авторизации
  void _checkAuthorizationStatus(int? statusCode) {
    if (statusCode == 401) {
      _consecutiveAuthCheckFailures++;
      debugPrint(
        '[ApiService] Auth check failure #$_consecutiveAuthCheckFailures/$_authCheckFailureThreshold',
      );
      if (_consecutiveAuthCheckFailures >= _authCheckFailureThreshold) {
        debugPrint('[ApiService] Sustained auth check failure (401) - logout');
        _consecutiveAuthCheckFailures = 0;
        onUnauthorized?.call();
      }
      throw UnauthorizedException(
        'Код доступа недействителен',
        statusCode: statusCode,
      );
    }
    if (_consecutiveAuthCheckFailures > 0) {
      debugPrint('[ApiService] Auth check recovered, resetting failure counter');
      _consecutiveAuthCheckFailures = 0;
    }
  }

  Future<List<Playlist>> getPlaylists(
    String code, {
    bool checkAuth = true,
  }) async {
    try {
      debugPrint('[ApiService] GET /schedule/playlists?code=$code');
      final response = await _dio.get(
        '$baseUrl/schedule/playlists',
        queryParameters: {
          'code': code,
          't': DateTime.now().millisecondsSinceEpoch,
        },
      );

      if (checkAuth) {
        _checkAuthorizationStatus(response.statusCode);
      }

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data;
        } else {
          throw Exception('Некорректный формат ответа от сервера');
        }

        if (data['error'] != null && data['error'] == 'Unauthorized') {
          if (checkAuth) {
            onUnauthorized?.call();
            throw UnauthorizedException(
              'Код доступа недействителен',
              statusCode: 401,
            );
          }
        }

        if (data['playlists'] != null && data['playlists'] is List) {
          return (data['playlists'] as List)
              .map((playlist) => Playlist.fromJson(playlist))
              .toList();
        } else {
          throw Exception('Ответ не содержит ключ "playlists"');
        }
      }

      throw Exception(
        'Неверный код или ошибка сервера (статус: ${response.statusCode})',
      );
    } on DioException catch (e) {
      if (checkAuth) {
        _checkAuthorizationStatus(e.response?.statusCode);
      }

      if (e.type == DioExceptionType.connectionTimeout) {
        throw NetworkException('Тайм-аут подключения к серверу');
      } else if (e.type == DioExceptionType.receiveTimeout) {
        throw NetworkException('Тайм-аут получения данных от сервера');
      } else if (e.type == DioExceptionType.sendTimeout) {
        throw NetworkException('Тайм-аут отправки данных на сервер');
      } else if (e.type == DioExceptionType.unknown) {
        if (e.error != null &&
            e.error.toString().contains('Invalid HTTP header field value')) {
          throw NetworkException(
            'Код содержит недопустимые символы. Используйте только латиницу и цифры',
          );
        } else if (e.error != null &&
            e.error.toString().contains('Connection closed')) {
          throw NetworkException(
            'Соединение с сервером прервано. Проверьте интернет соединение',
          );
        } else if (e.error != null &&
            e.error.toString().contains('SocketException')) {
          throw NetworkException(
            'Нет подключения к интернету. Проверьте соединение',
          );
        } else if (e.error != null &&
            e.error.toString().contains('HandshakeException')) {
          throw NetworkException('Ошибка SSL соединения с сервером');
        } else {
          throw NetworkException(
            'Ошибка сети: ${e.error?.toString() ?? e.message ?? 'Неизвестная ошибка'}',
          );
        }
      } else {
        throw NetworkException('Ошибка сети: ${e.message ?? e.toString()}');
      }
    } catch (e) {
      if (e is UnauthorizedException || e is NetworkException) {
        rethrow;
      }
      throw Exception('Неожиданная ошибка: $e');
    }
  }

  bool isValidCode(String code) {
    return code.length == 6 && RegExp(r'^[A-Z0-9]{6}$').hasMatch(code);
  }

  Future<List<Commercial>> getCommercials(
    String code, {
    bool checkAuth = true,
  }) async {
    try {
      debugPrint('[ApiService] GET /schedule/commercials?code=$code');
      final response = await _dio.get(
        '$baseUrl/schedule/commercials',
        queryParameters: {'code': code},
      );

      if (checkAuth) {
        _checkAuthorizationStatus(response.statusCode);
      }

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data;
        } else {
          throw Exception('Некорректный формат ответа от сервера');
        }

        if (data['error'] != null && data['error'] == 'Unauthorized') {
          if (checkAuth) {
            onUnauthorized?.call();
            throw UnauthorizedException(
              'Код доступа недействителен',
              statusCode: 401,
            );
          }
        }

        if (data['commercials'] != null && data['commercials'] is List) {
          return (data['commercials'] as List)
              .map((commercial) => Commercial.fromJson(commercial))
              .toList();
        } else {
          return [];
        }
      }

      throw Exception(
        'Ошибка загрузки рекламы (статус: ${response.statusCode})',
      );
    } on DioException catch (e) {
      if (checkAuth) {
        _checkAuthorizationStatus(e.response?.statusCode);
      }

      if (e.response?.statusCode == 404) {
        return [];
      } else if (e.type == DioExceptionType.connectionTimeout) {
        throw NetworkException('Тайм-аут подключения к серверу');
      } else {
        throw NetworkException('Ошибка загрузки рекламы: ${e.message}');
      }
    } catch (e) {
      if (e is UnauthorizedException || e is NetworkException) {
        rethrow;
      }
      throw Exception('Неожиданная ошибка: $e');
    }
  }

  /// Добавляет песню в черный список на сервере.
  ///
  /// Swagger: POST /schedule/ban_song — {in: formData, name: id}, никакого
  /// поля code. Раньше слали id в JSON-теле — сервер, читающий form-data
  /// (request.form), получал пустой id и бан тихо не применялся. Авторизация
  /// уже едет глобальным заголовком X-Auth-Token (см. setToken()), поэтому
  /// authCode здесь только как readiness-guard, в запрос не идёт.
  Future<void> banSong(int songId, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) {
      throw Exception('authCode пустой');
    }

    debugPrint('[ApiService] POST /schedule/ban_song id=$songId');
    try {
      final response = await _dio.post(
        '$baseUrl/schedule/ban_song',
        data: {'id': songId},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );

      final status = response.statusCode ?? 0;

      if (status == 401 || status == 403) {
        debugPrint('[ApiService] Unauthorized ($status)');
        _checkAuthorizationStatus(status);
        throw Exception('Unauthorized ($status)');
      }

      if (status >= 200 && status < 300) {
        debugPrint('[ApiService] Ban song success: $songId (status $status)');
      } else {
        throw Exception('Unexpected status: $status');
      }
    } on DioException catch (e) {
      if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
        debugPrint('[ApiService] Unauthorized (${e.response?.statusCode})');
        _checkAuthorizationStatus(e.response?.statusCode);
      }
      debugPrint('[ApiService] banSong DioException: ${e.message}');
      rethrow;
    }
  }

  /// Отправляет ID текущего трека на сервер (для истории проигрывания /
  /// индикатора "В ЭФИРЕ" в админке). Swagger: POST /schedule/current_song
  /// — {in: formData, name: id}. Fire-and-forget, сетевой сбой не должен
  /// влиять на воспроизведение.
  Future<void> sendCurrentSong(int songId, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) return;
    try {
      debugPrint('[ApiService] POST /schedule/current_song id=$songId');
      await _dio.post(
        '$baseUrl/schedule/current_song',
        data: {'id': songId},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      _recordTokenAuthResult(unauthorized: false);
    } on DioException catch (e) {
      debugPrint('[ApiService] sendCurrentSong error: ${e.message}');
      if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
        _recordTokenAuthResult(unauthorized: true);
      }
    } catch (e) {
      debugPrint('[ApiService] sendCurrentSong error: $e');
    }
  }

  /// Отправляет ID текущей играющей рекламы на сервер.
  /// Swagger: POST /schedule/current_commercial — {in: formData, name: id}.
  Future<void> sendCurrentCommercial(int commercialId, String authCode) async {
    try {
      debugPrint(
        '[ApiService] POST /schedule/current_commercial id=$commercialId',
      );
      await _dio.post(
        '$baseUrl/schedule/current_commercial',
        data: {'id': commercialId},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
    } catch (_) {
      // Не критично
    }
  }

  /// Отправляет статус канала (active/inactive).
  /// Тот же контракт что и у ban_song/current_song/current_commercial —
  /// form-data, без code в теле (авторизация глобальным заголовком).
  Future<void> sendChannelStatus(String status, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) return;

    try {
      debugPrint('[ApiService] PATCH /schedule/channel status=$status');
      await _dio.patch(
        '$baseUrl/schedule/channel',
        data: {'status': status},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      debugPrint('[ApiService] Channel status sent: $status');
      _recordTokenAuthResult(unauthorized: false);
    } on DioException catch (e) {
      debugPrint('[ApiService] DioException in sendChannelStatus: ${e.message}');
      if (e.response != null) {
        debugPrint('[ApiService] Response status: ${e.response?.statusCode}');
        try {
          debugPrint('[ApiService] Response data: ${e.response?.data}');
        } catch (_) {}
      }
      try {
        debugPrint('[ApiService] Request headers: ${e.requestOptions.headers}');
      } catch (_) {}
      if (e.response?.statusCode == 401 || e.response?.statusCode == 403) {
        // Разовый 401/403 тут раньше полностью игнорировался. Теперь — не
        // логаутим на КАЖДЫЙ такой сбой (единичный всё ещё может быть шумом),
        // но считаем через _recordTokenAuthResult: устойчивая серия (см.
        // _tokenAuthFailureThreshold) — реальный признак отозванного токена.
        debugPrint('[ApiService] Unauthorized while sending channel status: ${e.response?.statusCode}');
        _recordTokenAuthResult(unauthorized: true);
        return;
      }
      debugPrint('[ApiService] DioException sending channel status: ${e.message}');
    } catch (e) {
      debugPrint('[ApiService] Error sending channel status: $e');
    }
  }
}
