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
      debugPrint(
        '[ApiService] Requesting settings: $baseUrl/schedule/settings?code=$code',
      );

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
      debugPrint('[ApiService] Settings load error: ${e.message}');
      return null; // Не критично, вернем null и используем дефолт
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in getSongIsRandomSetting: $e');
      return null;
    }
  }

  /// Централизованная проверка авторизации
  void _checkAuthorizationStatus(int? statusCode) {
    if (statusCode == 401 || statusCode == 404 || statusCode == 403) {
      debugPrint(
        '[ApiService] Unauthorized access detected: $statusCode - triggering logout',
      );
      // Вызываем callback для logout
      onUnauthorized?.call();
      // Выбрасываем исключение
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
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      debugPrint(
        '[ApiService] Making request to: $baseUrl/schedule/playlists?code=$code&t=$timestamp',
      );

      final response = await _dio.get(
        '$baseUrl/schedule/playlists',
        queryParameters: {
          'code': code,
          't': DateTime.now()
              .millisecondsSinceEpoch, // Добавляем timestamp для предотвращения кеширования
        },
      );

      // Для отладки
      // debugPrint('[ApiService] Response Status: ${response.statusCode}');
      // debugPrint('[ApiService] Response Headers: ${response.headers}');
      // debugPrint('[ApiService] Response Data: ${response.data}');
      // debugPrint(
      //   '[ApiService] Response Data Type: ${response.data.runtimeType}',
      // );

      // Дополнительное логирование для диагностики ошибок авторизации
      if (response.data is Map && response.data['error'] != null) {
        debugPrint('[ApiService] Error in response: ${response.data['error']}');
      }

      // ЦЕНТРАЛИЗОВАННАЯ ПРОВЕРКА АВТОРИЗАЦИИ (только если включена)
      if (checkAuth) {
        _checkAuthorizationStatus(response.statusCode);
      }

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;

        // Dio может возвращать строку в вебе, которую нужно декодировать
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data;
        } else {
          throw Exception('Некорректный формат ответа от сервера');
        }

        // Проверяем, есть ли ошибка "Unauthorized" в ответе
        if (data['error'] != null && data['error'] == 'Unauthorized') {
          debugPrint(
            '[ApiService] Unauthorized error in response body - triggering logout',
          );
          // debugPrint('[ApiService] Full response data: $data');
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
      debugPrint('[ApiService] DioException caught:');
      debugPrint('[ApiService] Type: ${e.type}');
      debugPrint('[ApiService] Message: ${e.message}');
      debugPrint('[ApiService] Response: ${e.response}');
      debugPrint('[ApiService] Error: ${e.error}');

      // ЦЕНТРАЛИЗОВАННАЯ ПРОВЕРКА АВТОРИЗАЦИИ при DioException (только если включена)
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
        // Обрабатываем DioExceptionType.unknown (часто связан с сетевыми проблемами)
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
      debugPrint('[ApiService] Unexpected error in getPlaylists: $e');
      debugPrint('[ApiService] Error type: ${e.runtimeType}');

      // Пробрасываем UnauthorizedException и NetworkException дальше
      if (e is UnauthorizedException || e is NetworkException) {
        rethrow;
      }

      if (e is DioException) {
        debugPrint('[ApiService] DioException type: ${e.type}');
        debugPrint('[ApiService] DioException message: ${e.message}');
        debugPrint('[ApiService] DioException response: ${e.response}');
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
      debugPrint(
        '[ApiService] Making request to: $baseUrl/schedule/commercials?code=$code',
      );

      final response = await _dio.get(
        '$baseUrl/schedule/commercials',
        queryParameters: {'code': code},
      );

      // debugPrint(
      //   '[ApiService] Commercials Response Status: ${response.statusCode}',
      // );
      // debugPrint('[ApiService] Commercials Response Data: ${response.data}');

      // Дополнительное логирование для диагностики ошибок авторизации
      if (response.data is Map && response.data['error'] != null) {
        debugPrint(
          '[ApiService] Error in commercials response: ${response.data['error']}',
        );
      }

      // ЦЕНТРАЛИЗОВАННАЯ ПРОВЕРКА АВТОРИЗАЦИИ (только если включена)
      if (checkAuth) {
        _checkAuthorizationStatus(response.statusCode);
      }

      if (response.statusCode == 200) {
        final Map<String, dynamic> data;

        // Dio может возвращать строку в вебе, которую нужно декодировать
        if (response.data is String && (response.data as String).isNotEmpty) {
          data = jsonDecode(response.data);
        } else if (response.data is Map) {
          data = response.data;
        } else {
          throw Exception('Некорректный формат ответа от сервера');
        }

        // Проверяем, есть ли ошибка "Unauthorized" в ответе
        if (data['error'] != null && data['error'] == 'Unauthorized') {
          debugPrint(
            '[ApiService] Unauthorized error in commercials response - triggering logout',
          );
          debugPrint('[ApiService] Full commercials response data: $data');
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
          debugPrint(
            '[ApiService] Response does not contain "commercials" key',
          );
          return [];
        }
      }

      throw Exception(
        'Ошибка загрузки рекламы (статус: ${response.statusCode})',
      );
    } on DioException catch (e) {
      // ЦЕНТРАЛИЗОВАННАЯ ПРОВЕРКА АВТОРИЗАЦИИ при DioException (только если включена)
      if (checkAuth) {
        _checkAuthorizationStatus(e.response?.statusCode);
      }

      if (e.response?.statusCode == 404) {
        debugPrint(
          '[ApiService] No commercials found (404), returning empty list',
        );
        return [];
      } else if (e.type == DioExceptionType.connectionTimeout) {
        throw NetworkException('Тайм-аут подключения к серверу');
      } else {
        debugPrint('[ApiService] Error loading commercials: ${e.message}');
        throw NetworkException('Ошибка загрузки рекламы: ${e.message}');
      }
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in getCommercials: $e');

      // Пробрасываем UnauthorizedException и NetworkException дальше
      if (e is UnauthorizedException || e is NetworkException) {
        rethrow;
      }

      throw Exception('Неожиданная ошибка: $e');
    }
  }

  /// Отправляет ID текущего играющего трека (музыки) на сервер
  Future<void> sendCurrentSong(int songId, String authCode) async {
    try {
      debugPrint('[ApiService] Sending current song ID to server: $songId');

      final response = await _dio.post(
        '$baseUrl/schedule/current_song',
        data: {'id': songId},
        options: Options(
          contentType: 'application/json',
          headers: {'X-Auth-Token': authCode},
        ),
      );

      if (response.statusCode == 201 || response.statusCode == 200) {
        debugPrint('[ApiService] Current song ID sent successfully: $songId');
      } else {
        debugPrint(
          '[ApiService] Unexpected response status: ${response.statusCode}',
        );
      }
    } on DioException catch (e) {
      debugPrint('[ApiService] Error sending current song: ${e.message}');
      // Не выбрасываем исключение - это не критичная операция
      // Просто логируем ошибку
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in sendCurrentSong: $e');
      // Не выбрасываем исключение - это не критичная операция
    }
  }

  /// Добавляет песню в черный список на сервере
  Future<void> banSong(int songId, String authCode) async {
    try {
      debugPrint('[ApiService] Banning song ID on server: $songId');

      final response = await _dio.post(
        '$baseUrl/schedule/ban_song',
        data: {'id': songId},
        options: Options(
          contentType: 'application/json',
          headers: {'X-Auth-Token': authCode},
        ),
      );

      if (response.statusCode == 201 || response.statusCode == 200) {
        debugPrint('[ApiService] Song banned successfully on server: $songId');
      } else {
        debugPrint(
          '[ApiService] Unexpected response status when banning song: ${response.statusCode}',
        );
      }
    } on DioException catch (e) {
      debugPrint('[ApiService] Error banning song: ${e.message}');
      // Не выбрасываем исключение - это не критичная операция
      // Просто логируем ошибку
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in banSong: $e');
      // Не выбрасываем исключение - это не критичная операция
    }
  }

  /// Отправляет ID текущей играющей рекламы на сервер
  Future<void> sendCurrentCommercial(int commercialId, String authCode) async {
    try {
      debugPrint(
        '[ApiService] Sending current commercial ID to server: $commercialId',
      );

      final response = await _dio.post(
        '$baseUrl/schedule/current_commercial',
        data: {'id': commercialId},
        options: Options(
          contentType: 'application/json',
          headers: {'X-Auth-Token': authCode},
        ),
      );

      if (response.statusCode == 201 || response.statusCode == 200) {
        debugPrint(
          '[ApiService] Current commercial ID sent successfully: $commercialId',
        );
      } else {
        debugPrint(
          '[ApiService] Unexpected response status: ${response.statusCode}',
        );
      }
    } on DioException catch (e) {
      debugPrint('[ApiService] Error sending current commercial: ${e.message}');
      // Не выбрасываем исключение - это не критичная операция
      // Просто логируем ошибку
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in sendCurrentCommercial: $e');
      // Не выбрасываем исключение - это не критичная операция
    }
  }
}
