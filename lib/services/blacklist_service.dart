import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';

// Исключение для превышения лимита добавлений в черный список
class BlacklistLimitExceededException implements Exception {
  final String message;
  final DateTime? unblockTime;
  
  BlacklistLimitExceededException(this.message, [this.unblockTime]);
  
  @override
  String toString() => message;
}

// Исключение для недостаточного количества треков
class BlacklistNotEnoughTracksException implements Exception {
  final String message;
  
  BlacklistNotEnoughTracksException(this.message);
  
  @override
  String toString() => message;
}

class BlacklistService extends ChangeNotifier {
  static const String _blacklistKey = 'blacklisted_tracks';
  static const String _blacklistTimestampsKey = 'blacklist_add_timestamps';
  static const int maxAdditionsPerHour = 10;
  
  final Set<int> _blacklistedTrackIds = {};
  List<DateTime> _addTimestamps = []; // Времена добавлений треков

  Set<int> get blacklistedTrackIds => Set.from(_blacklistedTrackIds);

  // Загрузка черного списка при инициализации
  Future<void> loadBlacklist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final blacklistString = prefs.getString(_blacklistKey);

      if (blacklistString != null && blacklistString.isNotEmpty) {
        final trackIds = blacklistString.split(',').map(int.parse).toSet();
        _blacklistedTrackIds.addAll(trackIds);
        debugPrint(
          '[BlacklistService] Loaded ${_blacklistedTrackIds.length} blacklisted tracks',
        );
      }
      
      // Загружаем времена добавлений
      final timestampsString = prefs.getString(_blacklistTimestampsKey);
      if (timestampsString != null && timestampsString.isNotEmpty) {
        final timestamps = timestampsString
            .split(',')
            .map((s) => DateTime.fromMillisecondsSinceEpoch(int.parse(s)))
            .toList();
        _addTimestamps = timestamps;
        // Сортируем по времени (самый старый первый)
        _addTimestamps.sort();
        debugPrint(
          '[BlacklistService] Loaded ${_addTimestamps.length} add timestamps',
        );
      }
      
      // Очищаем устаревшие записи при загрузке
      _cleanOldTimestamps();
    } catch (e) {
      debugPrint('[BlacklistService] Error loading blacklist: $e');
    }
  }

  // Сохранение черного списка
  Future<void> _saveBlacklist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final blacklistString = _blacklistedTrackIds.join(',');
      await prefs.setString(_blacklistKey, blacklistString);
      debugPrint(
        '[BlacklistService] Saved blacklist: ${_blacklistedTrackIds.length} tracks',
      );
    } catch (e) {
      debugPrint('[BlacklistService] Error saving blacklist: $e');
    }
  }
  
  // Сохранение времен добавлений
  Future<void> _saveTimestamps() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final timestampsString = _addTimestamps
          .map((dt) => dt.millisecondsSinceEpoch.toString())
          .join(',');
      await prefs.setString(_blacklistTimestampsKey, timestampsString);
      debugPrint(
        '[BlacklistService] Saved ${_addTimestamps.length} add timestamps',
      );
    } catch (e) {
      debugPrint('[BlacklistService] Error saving timestamps: $e');
    }
  }
  
  // Очистка устаревших времен добавлений (старше часа)
  void _cleanOldTimestamps() {
    final now = DateTime.now();
    final oneHourAgo = now.subtract(const Duration(hours: 1));
    _addTimestamps.removeWhere((timestamp) => timestamp.isBefore(oneHourAgo));
    // Сортируем по времени (самый старый первый)
    _addTimestamps.sort();
  }
  
  // Проверка лимита добавлений за час
  void _checkHourlyLimit() {
    _cleanOldTimestamps();
    
    if (_addTimestamps.length >= maxAdditionsPerHour) {
      // Находим время, когда будет разблокировано (через час после первого добавления в текущем периоде)
      final oldestTimestamp = _addTimestamps.first;
      final unblockTime = oldestTimestamp.add(const Duration(hours: 1));
      
      throw BlacklistLimitExceededException(
        'Достигнут лимит: можно добавить максимум $maxAdditionsPerHour треков в час. Повторите попытку через ${_getTimeUntilUnblock(unblockTime)}.',
        unblockTime,
      );
    }
  }
  
  // Проверка, заблокирован ли лимит (публичный метод)
  bool isBlockedByLimit() {
    _cleanOldTimestamps();
    return _addTimestamps.length >= maxAdditionsPerHour;
  }
  
  // Получение времени разблокировки (публичный метод)
  DateTime? getUnblockTime() {
    _cleanOldTimestamps();
    if (_addTimestamps.length >= maxAdditionsPerHour) {
      final oldestTimestamp = _addTimestamps.first;
      return oldestTimestamp.add(const Duration(hours: 1));
    }
    return null;
  }
  
  // Получение сообщения об ошибке лимита (публичный метод)
  String? getLimitErrorMessage() {
    final unblockTime = getUnblockTime();
    if (unblockTime != null) {
      return 'Достигнут лимит: можно добавить максимум $maxAdditionsPerHour треков в час. Повторите попытку через ${_getTimeUntilUnblock(unblockTime)}.';
    }
    return null;
  }
  
  // Получение времени до разблокировки в удобном формате
  String _getTimeUntilUnblock(DateTime unblockTime) {
    final now = DateTime.now();
    if (unblockTime.isBefore(now)) {
      return 'момент';
    }
    
    final difference = unblockTime.difference(now);
    if (difference.inMinutes < 1) {
      return 'менее минуты';
    } else if (difference.inMinutes < 60) {
      return '${difference.inMinutes} ${_pluralizeMinutes(difference.inMinutes)}';
    } else {
      final hours = difference.inHours;
      final minutes = difference.inMinutes % 60;
      if (minutes == 0) {
        return '${hours} ${_pluralizeHours(hours)}';
      } else {
        return '${hours} ${_pluralizeHours(hours)} ${minutes} ${_pluralizeMinutes(minutes)}';
      }
    }
  }
  
  String _pluralizeMinutes(int minutes) {
    if (minutes % 10 == 1 && minutes % 100 != 11) {
      return 'минуту';
    } else if (minutes % 10 >= 2 && minutes % 10 <= 4 && (minutes % 100 < 10 || minutes % 100 >= 20)) {
      return 'минуты';
    } else {
      return 'минут';
    }
  }
  
  String _pluralizeHours(int hours) {
    if (hours % 10 == 1 && hours % 100 != 11) {
      return 'час';
    } else if (hours % 10 >= 2 && hours % 10 <= 4 && (hours % 100 < 10 || hours % 100 >= 20)) {
      return 'часа';
    } else {
      return 'часов';
    }
  }

  // Быстрое добавление трека в черный список (только в память, без сохранения)
  // Используется для немедленного отклика UI, сохранение происходит асинхронно
  void addToBlacklistFast(int trackId) {
    if (_blacklistedTrackIds.contains(trackId)) {
      return; // Уже в черном списке
    }
    
    // Проверяем лимит перед добавлением
    _checkHourlyLimit();
    
    // Добавляем трек и записываем время добавления
    _blacklistedTrackIds.add(trackId);
    _addTimestamps.add(DateTime.now());
    // Сортируем по времени (самый старый первый)
    _addTimestamps.sort();
    
    // Сохраняем времена добавлений в фоне
    _saveTimestamps().catchError((e) {
      debugPrint('[BlacklistService] Error saving timestamps: $e');
    });
    
    notifyListeners();
    debugPrint(
      '[BlacklistService] Added track $trackId to blacklist (fast, memory only). Total in last hour: ${_addTimestamps.length}/$maxAdditionsPerHour',
    );
  }

  // Добавление трека в черный список с сохранением
  Future<void> addToBlacklist(int trackId) async {
    // Проверяем, не добавлен ли уже (может быть добавлен через addToBlacklistFast)
    if (_blacklistedTrackIds.contains(trackId)) {
      // Просто сохраняем в этом случае
      await _saveBlacklist();
      return;
    }
    _blacklistedTrackIds.add(trackId);
    await _saveBlacklist();
    notifyListeners();
    debugPrint('[BlacklistService] Added track $trackId to blacklist');
  }

  // Удаление трека из черного списка
  Future<void> removeFromBlacklist(int trackId) async {
    _blacklistedTrackIds.remove(trackId);
    await _saveBlacklist();
    notifyListeners();
    debugPrint('[BlacklistService] Removed track $trackId from blacklist');
  }

  // Проверка, заблокирован ли трек
  bool isTrackBlacklisted(int trackId) {
    return _blacklistedTrackIds.contains(trackId);
  }

  // Получение заблокированных треков из плейлиста
  List<Track> getBlacklistedTracksFromPlaylist(Playlist playlist) {
    return playlist.tracks
        .where((track) => isTrackBlacklisted(track.id))
        .toList();
  }

  // Фильтрация плейлиста (удаление заблокированных треков)
  List<Track> filterPlaylistTracks(List<Track> tracks) {
    return tracks.where((track) => !isTrackBlacklisted(track.id)).toList();
  }

  // Очистка всего черного списка
  Future<void> clearBlacklist() async {
    _blacklistedTrackIds.clear();
    await _saveBlacklist();
    notifyListeners();
    debugPrint('[BlacklistService] Cleared blacklist');
  }
}
