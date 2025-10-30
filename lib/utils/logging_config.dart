import 'package:flutter/foundation.dart';

/// Управление логированием в приложении
class LoggingConfig {
  // Флаг для отключения логирования буфера
  static const bool enableBufferLogging = false;

  // Флаг для отключения детального логирования аудио
  static const bool enableAudioLogging = true;

  // Флаг для отключения логирования сети
  static const bool enableNetworkLogging = true;

  // Флаг для отключения логирования кэша
  static const bool enableCacheLogging = true;

  // Флаг для отключения логирования расписания
  static const bool enableScheduleLogging = true;

  // Проверка, нужно ли логировать в принципе (только в debug режиме)
  static bool get shouldLog => kDebugMode;

  // Условное логирование буфера
  static void logBuffer(String message) {
    if (enableBufferLogging && shouldLog) {
      debugPrint('[BUFFER] $message');
    }
  }

  // Условное логирование аудио
  static void logAudio(String message) {
    if (enableAudioLogging && shouldLog) {
      debugPrint('[AUDIO] $message');
    }
  }

  // Условное логирование сети
  static void logNetwork(String message) {
    if (enableNetworkLogging && shouldLog) {
      debugPrint('[NETWORK] $message');
    }
  }

  // Условное логирование кэша
  static void logCache(String message) {
    if (enableCacheLogging && shouldLog) {
      debugPrint('[CACHE] $message');
    }
  }

  // Условное логирование расписания
  static void logSchedule(String message) {
    if (enableScheduleLogging && shouldLog) {
      debugPrint('[SCHEDULE] $message');
    }
  }

  // Общее условное логирование
  static void log(String message) {
    if (shouldLog) {
      debugPrint(message);
    }
  }
}
