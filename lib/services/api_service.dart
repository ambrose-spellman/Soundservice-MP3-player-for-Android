import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';

class ApiService {
  static const String baseUrl = 'https://soundservice.me/api/v1';
  final Dio _dio = Dio();

  ApiService() {
    _dio.options.connectTimeout = const Duration(seconds: 10);
    _dio.options.receiveTimeout = const Duration(seconds: 10);
  }

  Future<List<Playlist>> getPlaylists(String code) async {
    try {
      // Добавляем User-Agent для лучшей совместимости
      _dio.options.headers['User-Agent'] = 'SoundService/1.0';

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
      if (e.response?.statusCode == 404 || e.response?.statusCode == 401) {
        throw Exception('Неверный код доступа (${e.response?.statusCode})');
      } else if (e.type == DioExceptionType.connectionTimeout) {
        throw Exception('Тайм-аут подключения к серверу');
      } else {
        throw Exception('Ошибка сети: ${e.message}');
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
}
