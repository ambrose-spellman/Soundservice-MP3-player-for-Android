import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';
import '../exceptions/api_exceptions.dart';

class ApiService {
  static const String baseUrl = 'https://soundservice.me/api/v1';
  final Dio _dio = Dio();

  /// Callback для обработки неавторизованного доступа
  /// Вызывается при получении 401, 403, 404 от сервера
  Function()? onUnauthorized;

  ApiService() {
    // Настройка таймаутов и параметров соединения
    _dio.options.connectTimeout = const Duration(seconds: 30);
    _dio.options.receiveTimeout = const Duration(seconds: 30);
    _dio.options.sendTimeout = const Duration(seconds: 30);

    // Настройка заголовков по умолчанию
    _dio.options.headers = {
      'User-Agent': 'SoundService/1.0',
      'Accept': 'application/json',
      'Content-Type': 'application/json',
      'Cache-Control': 'no-cache, no-store, must-revalidate',
      'Pragma': 'no-cache',
      'Expires': '0',
    };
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

  /// Централизованная проверка авторизации
  void _checkAuthorizationStatus(int? statusCode) {
    if (statusCode == 401 || statusCode == 404 || statusCode == 403) {
      debugPrint('[ApiService] Unauthorized ($statusCode) - logout');
      onUnauthorized?.call();
      throw UnauthorizedException(
        'Код доступа недействителен',
        statusCode: statusCode,
      );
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

  /// Отправляет ID текущего играющего трека (музыки) на сервер
  Future<void> sendCurrentSong(int songId, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) return;

    try {
      debugPrint('[ApiService] POST /schedule/current_song id=$songId');
      // Отправляем id трека вместе с кодом безопасности в теле запроса
      final response = await _dio.post(
        '$baseUrl/schedule/current_song',
        data: {'id': songId, 'code': authCode},
        options: Options(
          contentType: 'application/json',
        ),
      );

      if (response.statusCode == 401 || response.statusCode == 403) {
        debugPrint('[ApiService] Unauthorized (${response.statusCode})');
        return;
      }
    } on DioException catch (e) {
      debugPrint('[ApiService] DioException in sendCurrentSong: ${e.message}');
      if (e.response != null) {
        debugPrint('[ApiService] Response status: ${e.response?.statusCode}');
        try {
          debugPrint('[ApiService] Response data: ${e.response?.data}');
        } catch (_) {}
      }
      try {
        debugPrint('[ApiService] Request headers: ${e.requestOptions.headers}');
      } catch (_) {}
      if (e.response?.statusCode == 401) {
        debugPrint('[ApiService] Unauthorized (401)');
      }
    } catch (e) {
      // Не критично
    }
  }

  /// Добавляет песню в черный список на сервере
  Future<void> banSong(int songId, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) {
      throw Exception('authCode пустой');
    }

    debugPrint('[ApiService] POST /schedule/ban_song id=$songId');
    try {
      final response = await _dio.post(
        '$baseUrl/schedule/ban_song',
        data: {'id': songId, 'code': authCode},
        options: Options(
          contentType: 'application/json',
          headers: {'X-Auth-Token': authCode},
        ),
      );

      if (response.statusCode == 401 || response.statusCode == 403) {
        debugPrint('[ApiService] Unauthorized (${response.statusCode})');
        _checkAuthorizationStatus(response.statusCode);
        throw Exception('Unauthorized (${response.statusCode})');
      }

      if (response.statusCode == 201 || response.statusCode == 200) {
        debugPrint('[ApiService] Ban song success: $songId');
      } else {
        throw Exception('Unexpected status: ${response.statusCode}');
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

  /// Отправляет ID текущей играющей рекламы на сервер
  Future<void> sendCurrentCommercial(int commercialId, String authCode) async {
    try {
      debugPrint(
        '[ApiService] POST /schedule/current_commercial id=$commercialId',
      );
      await _dio.post(
        '$baseUrl/schedule/current_commercial',
        data: {'id': commercialId},
        options: Options(
          contentType: 'application/json',
          headers: {'X-Auth-Token': authCode},
        ),
      );
    } catch (_) {
      // Не критично
    }
  }

  /// Отправляет статус канала (active/inactive)
  Future<void> sendChannelStatus(String status, String authCode) async {
    if (authCode.isEmpty || authCode.trim().isEmpty) return;

    try {
      debugPrint('[ApiService] PATCH /schedule/channel status=$status');
      // Отправляем статус канала вместе с кодом безопасности в теле запроса
      await _dio.patch(
        '$baseUrl/schedule/channel',
        data: {'status': status, 'code': authCode},
        options: Options(
          contentType: 'application/json',
        ),
      );
      debugPrint('[ApiService] Channel status sent: $status');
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
        // Не вызываем _checkAuthorizationStatus для не-критичных fire-and-forget вызовов
        // чтобы случайные 401/403 от менее важных endpoint'ов не приводили к автоматическому logout.
        debugPrint('[ApiService] Unauthorized while sending channel status: ${e.response?.statusCode} (ignored for channel status)');
        return;
      }
      debugPrint('[ApiService] DioException sending channel status: ${e.message}');
    } catch (e) {
      debugPrint('[ApiService] Error sending channel status: $e');
    }
  }
}
