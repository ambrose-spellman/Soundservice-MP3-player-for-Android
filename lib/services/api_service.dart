import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';
import '../models/commercial.dart';

class ApiService {
  static const String baseUrl = 'https://soundservice.me/api/v1';
  final Dio _dio = Dio();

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
    };
  }

  Future<List<Playlist>> getPlaylists(String code) async {
    try {
      debugPrint(
        '[ApiService] Making request to: $baseUrl/schedule/playlists?code=$code',
      );

      final response = await _dio.get(
        '$baseUrl/schedule/playlists',
        queryParameters: {'code': code},
      );

      // Для отладки
      debugPrint('[ApiService] Response Status: ${response.statusCode}');
      debugPrint('[ApiService] Response Headers: ${response.headers}');
      debugPrint('[ApiService] Response Data: ${response.data}');
      debugPrint(
        '[ApiService] Response Data Type: ${response.data.runtimeType}',
      );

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

      if (e.response?.statusCode == 404 || e.response?.statusCode == 401) {
        throw Exception('Неверный код доступа (${e.response?.statusCode})');
      } else if (e.type == DioExceptionType.connectionTimeout) {
        throw Exception('Тайм-аут подключения к серверу');
      } else if (e.type == DioExceptionType.receiveTimeout) {
        throw Exception('Тайм-аут получения данных от сервера');
      } else if (e.type == DioExceptionType.sendTimeout) {
        throw Exception('Тайм-аут отправки данных на сервер');
      } else if (e.type == DioExceptionType.unknown) {
        // Обрабатываем DioExceptionType.unknown (часто связан с сетевыми проблемами)
        if (e.error != null &&
            e.error.toString().contains('Connection closed')) {
          throw Exception(
            'Соединение с сервером прервано. Проверьте интернет соединение',
          );
        } else if (e.error != null &&
            e.error.toString().contains('SocketException')) {
          throw Exception('Нет подключения к интернету. Проверьте соединение');
        } else if (e.error != null &&
            e.error.toString().contains('HandshakeException')) {
          throw Exception('Ошибка SSL соединения с сервером');
        } else {
          throw Exception(
            'Ошибка сети: ${e.error?.toString() ?? e.message ?? 'Неизвестная ошибка'}',
          );
        }
      } else {
        throw Exception('Ошибка сети: ${e.message ?? e.toString()}');
      }
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in getPlaylists: $e');
      debugPrint('[ApiService] Error type: ${e.runtimeType}');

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

  Future<List<Commercial>> getCommercials(String code) async {
    try {
      debugPrint(
        '[ApiService] Making request to: $baseUrl/schedule/commercials?code=$code',
      );

      final response = await _dio.get(
        '$baseUrl/schedule/commercials',
        queryParameters: {'code': code},
      );

      debugPrint(
        '[ApiService] Commercials Response Status: ${response.statusCode}',
      );
      debugPrint('[ApiService] Commercials Response Data: ${response.data}');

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
      if (e.response?.statusCode == 404) {
        debugPrint(
          '[ApiService] No commercials found (404), returning empty list',
        );
        return [];
      } else if (e.type == DioExceptionType.connectionTimeout) {
        throw Exception('Тайм-аут подключения к серверу');
      } else {
        debugPrint('[ApiService] Error loading commercials: ${e.message}');
        return [];
      }
    } catch (e) {
      debugPrint('[ApiService] Unexpected error in getCommercials: $e');
      return [];
    }
  }
}
