import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/foundation.dart';
import '../models/playlist.dart';

class BlacklistService extends ChangeNotifier {
  static const String _blacklistKey = 'blacklisted_tracks';
  final Set<int> _blacklistedTrackIds = {};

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

  // Добавление трека в черный список
  Future<void> addToBlacklist(int trackId) async {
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
