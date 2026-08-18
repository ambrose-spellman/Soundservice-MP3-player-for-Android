class Commercial {
  final String name;
  final String startDate;
  final String endDate;
  final String startTime;
  final List<String> times;
  final List<int> days;
  final int period; // в минутах
  final bool live;
  final List<CommercialTrack> tracks;

  const Commercial({
    required this.name,
    required this.startDate,
    required this.endDate,
    required this.startTime,
    required this.times,
    required this.days,
    required this.period,
    required this.live,
    required this.tracks,
  });

  factory Commercial.fromJson(Map<String, dynamic> json) {
    final times = (json['times'] as List<dynamic>?)?.cast<String>() ?? [];
    final days = (json['days'] as List<dynamic>?)?.cast<int>() ?? [];
    final tracks =
        (json['tracks'] as List<dynamic>?)
            ?.map((track) => CommercialTrack.fromJson(track))
            .toList() ??
        [];

    return Commercial(
      name: json['name'] ?? '',
      startDate: json['start_date'] ?? '01.01.1970',
      endDate: json['end_date'] ?? '31.12.2099',
      startTime: json['start_time'] ?? '00:00',
      times: times,
      days: days,
      period: json['period'] ?? 0,
      live: json['live'] ?? false,
      tracks: tracks,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'name': name,
      'start_date': startDate,
      'end_date': endDate,
      'start_time': startTime,
      'times': times,
      'days': days,
      'period': period,
      'live': live,
      'tracks': tracks.map((track) => track.toJson()).toList(),
    };
  }

  /// Проверяет, активна ли реклама в указанное время
  bool isActiveAt(DateTime time) {
    // Проверка флага live
    if (!live) return false;

    // Проверка дней недели (если массив пустой - не проигрывать)
    if (days.isEmpty) return false;

    int weekdayApi = time.weekday - 1; // Mon=0..Sun=6
    if (!days.contains(weekdayApi)) return false;

    // Проверка даты
    DateTime start = _parseDate(startDate);
    DateTime end = _parseDate(endDate);
    // ВАЖНО: end date включает ВЕСЬ день
    end = DateTime(end.year, end.month, end.day, 23, 59, 59);

    if (time.isBefore(start) || time.isAfter(end)) {
      return false;
    }

    return true;
  }

  /// Проверяет, должна ли реклама проиграться в указанное время
  bool shouldPlayAt(DateTime time) {
    if (!isActiveAt(time)) return false;

    int currentMinutes = time.hour * 60 + time.minute;

    // 1. Проверяем точные времена из массива times
    for (String timeStr in times) {
      int targetMinutes = _timeToMinutes(timeStr);
      if (currentMinutes == targetMinutes) {
        return true;
      }
    }

    // 2. Проверяем периодическое расписание
    if (period > 0) {
      int startMinutes = _timeToMinutes(startTime);

      // Если текущее время >= времени начала
      if (currentMinutes >= startMinutes) {
        int minutesSinceStart = currentMinutes - startMinutes;
        // Проверяем, кратно ли периоду
        if (minutesSinceStart % period == 0) {
          return true;
        }
      }
    }

    return false;
  }

  /// Возвращает следующее время проигрывания рекламы после указанного времени
  DateTime? getNextPlayTime(DateTime currentTime) {
    if (!live || days.isEmpty) return null;

    // Начинаем с текущей минуты
    DateTime checkTime = DateTime(
      currentTime.year,
      currentTime.month,
      currentTime.day,
      currentTime.hour,
      currentTime.minute,
    );

    // Проверяем следующие 7 дней
    for (int dayOffset = 0; dayOffset < 7; dayOffset++) {
      DateTime checkDay = checkTime.add(Duration(days: dayOffset));

      // Проверяем, входит ли день в диапазон дат
      DateTime start = _parseDate(startDate);
      DateTime end = _parseDate(endDate);
      end = DateTime(end.year, end.month, end.day, 23, 59, 59);
      if (checkDay.isBefore(start) || checkDay.isAfter(end)) {
        continue;
      }

      // Проверяем день недели
      int weekdayApi = checkDay.weekday - 1; // Mon=0..Sun=6
      if (!days.contains(weekdayApi)) {
        continue;
      }

      // В первый день проверяем только времена после текущего
      int startMinute = (dayOffset == 0)
          ? currentTime.hour * 60 + currentTime.minute
          : 0;

      DateTime? nextCandidate;

      // Точные времена и периодическое расписание образуют объединение.
      // Не возвращаемся сразу из цикла: массив times может прийти
      // несортированным, а ближайшим слотом может оказаться периодический.
      for (String timeStr in times) {
        final targetMinutes = _timeToMinutes(timeStr);
        if (targetMinutes > startMinute) {
          final candidate = DateTime(
            checkDay.year,
            checkDay.month,
            checkDay.day,
            targetMinutes ~/ 60,
            targetMinutes % 60,
          );
          if (nextCandidate == null || candidate.isBefore(nextCandidate)) {
            nextCandidate = candidate;
          }
        }
      }

      // Проверяем периодические времена
      if (period > 0) {
        int startMinutes = _timeToMinutes(startTime);
        int currentMinutes = startMinute;

        // Начинаем с начального времени или позже
        if (currentMinutes < startMinutes) {
          currentMinutes = startMinutes;
        } else {
          // Округляем до следующего периода
          int minutesSinceStart = currentMinutes - startMinutes;
          int periodsElapsed = (minutesSinceStart / period).ceil();
          currentMinutes = startMinutes + (periodsElapsed * period);
        }

        // Проверяем, что не превысили конец дня
        if (currentMinutes < 1440) {
          // 24 * 60
          final candidate = DateTime(
            checkDay.year,
            checkDay.month,
            checkDay.day,
            currentMinutes ~/ 60,
            currentMinutes % 60,
          );
          if (nextCandidate == null || candidate.isBefore(nextCandidate)) {
            nextCandidate = candidate;
          }
        }
      }

      if (nextCandidate != null) return nextCandidate;
    }

    return null;
  }

  DateTime _parseDate(String date) {
    // Формат: dd.MM.yyyy
    final parts = date.split('.');
    return DateTime(
      int.parse(parts[2]),
      int.parse(parts[1]),
      int.parse(parts[0]),
    );
  }

  int _timeToMinutes(String time) {
    final parts = time.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }
}

class CommercialTrack {
  final int id;
  final String url;
  final String? localPath;

  const CommercialTrack({required this.id, required this.url, this.localPath});

  factory CommercialTrack.fromJson(Map<String, dynamic> json) {
    return CommercialTrack(
      id: json['id'],
      url: json['url'],
      localPath: json['local_path'],
    );
  }

  Map<String, dynamic> toJson() {
    return {'id': id, 'url': url, 'local_path': localPath};
  }

  CommercialTrack copyWith({int? id, String? url, String? localPath}) {
    return CommercialTrack(
      id: id ?? this.id,
      url: url ?? this.url,
      localPath: localPath ?? this.localPath,
    );
  }
}
