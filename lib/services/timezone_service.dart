import 'package:flutter/foundation.dart';

class TimezoneService {
  // Расписание задаётся по времени Астаны (UTC+5). Казахстан перешёл на
  // единый часовой пояс, поэтому не используем часовой пояс устройства для
  // выбора активного плейлиста.
  static const int _serverUtcOffset = 5; // UTC+5 для Астаны

  static int get serverUtcOffset => _serverUtcOffset;

  // Получаем текущий часовой пояс устройства
  static int getDeviceUtcOffset() {
    final now = DateTime.now();
    return now.timeZoneOffset.inHours;
  }

  // Получаем разность между устройством и сервером
  static int getTimezoneDifference() {
    final deviceOffset = getDeviceUtcOffset();
    return _serverUtcOffset - deviceOffset;
  }

  // Конвертируем локальное время в серверное (Алматы)
  static DateTime toServerTime(DateTime localTime) {
    final difference = getTimezoneDifference();
    return localTime.add(Duration(hours: difference));
  }

  // Конвертируем серверное время (Алматы) в локальное
  static DateTime fromServerTime(DateTime serverTime) {
    final difference = getTimezoneDifference();
    return serverTime.subtract(Duration(hours: difference));
  }

  // Получаем текущее время сервера (Алматы)
  static DateTime getServerTime() {
    return toServerTime(DateTime.now());
  }

  // Проверяем, активен ли плейлист по серверному времени (Алматы)
  static bool isPlaylistActiveByServerTime(String startTime, String endTime) {
    final serverNow = getServerTime();
    return _isTimeInRange(serverNow, startTime, endTime);
  }

  // Проверка времени в диапазоне
  static bool _isTimeInRange(DateTime time, String startTime, String endTime) {
    final currentMinutes = time.hour * 60 + time.minute;
    final startMinutes = _timeToMinutes(startTime);
    final endMinutes = _timeToMinutes(endTime);

    if (endMinutes > startMinutes) {
      return currentMinutes >= startMinutes && currentMinutes < endMinutes;
    } else {
      return currentMinutes >= startMinutes || currentMinutes < endMinutes;
    }
  }

  static int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  // Получаем информацию о часовых поясах для отладки
  static Map<String, dynamic> getTimezoneInfo() {
    final deviceOffset = getDeviceUtcOffset();
    final difference = getTimezoneDifference();
    final serverTime = getServerTime();
    final localTime = DateTime.now();

    return {
      'deviceUtcOffset': deviceOffset,
      'serverUtcOffset': _serverUtcOffset,
      'difference': difference,
      'localTime': localTime.toString(),
      'serverTime': serverTime.toString(),
      'isServerTimeAhead': difference > 0,
    };
  }

  // Логирование информации о часовых поясах
  static void logTimezoneInfo() {
    final info = getTimezoneInfo();
    debugPrint(
      '[TimezoneService] Device UTC offset: ${info['deviceUtcOffset']}',
    );
    debugPrint(
      '[TimezoneService] Server UTC offset: ${info['serverUtcOffset']}',
    );
    debugPrint(
      '[TimezoneService] Time difference: ${info['difference']} hours',
    );
    debugPrint('[TimezoneService] Local time: ${info['localTime']}');
    debugPrint('[TimezoneService] Server time: ${info['serverTime']}');
  }
}
