import '../models/playlist.dart';

/// Чистая логика расписания — без зависимостей, без I/O, без Flutter.
/// Легко тестируется: передай плейлисты + время → получи результат.
class ScheduleChecker {
  const ScheduleChecker._();

  /// Все плейлисты, активные в момент [time].
  static List<Playlist> getActivePlaylists(
    List<Playlist> playlists,
    DateTime time,
  ) {
    return playlists.where((p) => p.isActiveAt(time)).toList();
  }

  /// Первый активный плейлист в момент [time], или null.
  static Playlist? getActivePlaylist(
    List<Playlist> playlists,
    DateTime time,
  ) {
    for (final p in playlists) {
      if (p.isActiveAt(time)) return p;
    }
    return null;
  }

  /// Следующий плейлист, который начнётся после [time] (сегодня или завтра).
  /// Сортирует по startTime и возвращает первый с startTime > текущей минуты.
  /// Если сегодня ничего нет — возвращает первый по расписанию (завтра).
  static Playlist? getNextPlaylist(
    List<Playlist> playlists,
    DateTime time,
  ) {
    if (playlists.isEmpty) return null;

    final currentMinutes = time.hour * 60 + time.minute;

    final sorted = [...playlists]
      ..sort((a, b) => _timeToMinutes(a.startTime).compareTo(
            _timeToMinutes(b.startTime),
          ));

    for (final p in sorted) {
      if (_timeToMinutes(p.startTime) > currentMinutes) return p;
    }

    // Ничего не начинается сегодня позже — возвращаем первый (завтра)
    return sorted.first;
  }

  /// Есть ли хоть один активный плейлист в момент [time].
  static bool hasActivePlaylists(List<Playlist> playlists, DateTime time) {
    return playlists.any((p) => p.isActiveAt(time));
  }

  /// Ближайший момент строго после [time], когда активность какого-либо
  /// плейлиста может измениться (его start или end граница). Нужен для
  /// одноразового таймера-«будильника» вместо периодического опроса.
  ///
  /// Намеренно над-аппроксимирует: может вернуть границу, на которой активный
  /// набор фактически не меняется. Это безопасно — реакция (reconcile)
  /// идемпотентна. Возвращает null, если плейлистов нет.
  static DateTime? nextTransition(
    List<Playlist> playlists,
    DateTime time, {
    int lookAheadDays = 3,
  }) {
    if (playlists.isEmpty) return null;
    DateTime? best;
    for (var d = 0; d <= lookAheadDays; d++) {
      final day = DateTime(time.year, time.month, time.day)
          .add(Duration(days: d));
      for (final p in playlists) {
        for (final hhmm in [p.startTime, p.endTime]) {
          final parts = hhmm.split(':');
          // hour 24 (e.g. '24:00') normalizes to next midnight — that's fine.
          final cand = DateTime(
            day.year,
            day.month,
            day.day,
            int.parse(parts[0]),
            int.parse(parts[1]),
          );
          if (cand.isAfter(time) && (best == null || cand.isBefore(best))) {
            best = cand;
          }
        }
      }
    }
    return best;
  }

  static int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }
}
