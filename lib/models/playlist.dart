class Playlist {
  final int id;
  final String name;
  final String startTime;
  final String endTime;
  final List<int> days;
  final String startDate;
  final String endDate;
  final List<Track> tracks;

  const Playlist({
    required this.id,
    required this.name,
    required this.startTime,
    required this.endTime,
    required this.days,
    required this.startDate,
    required this.endDate,
    required this.tracks,
  });

  factory Playlist.fromJson(Map<String, dynamic> json) {
    final days = (json['days'] as List<dynamic>?)?.cast<int>() ?? [];
    final tracks =
        (json['songs']
                as List<dynamic>?) // API использует 'songs', а не 'tracks'
            ?.map((track) => Track.fromJson(track))
            .toList() ??
        [];

    return Playlist(
      id: json['id'],
      name: json['name'],
      startTime: json['start_time'] ?? '00:00',
      endTime: json['end_time'] ?? '23:59',
      days: days,
      startDate: json['start_date'] ?? '01.01.1970',
      endDate: json['end_date'] ?? '31.12.2099',
      tracks: tracks,
    );
  }

  bool isActiveAt(DateTime time) {
    // Проверяем время
    int currentMinutes = time.hour * 60 + time.minute;
    int startMinutes = _timeToMinutes(startTime);
    int endMinutes = _timeToMinutes(endTime);

    bool isMidnightCrossing = endMinutes <= startMinutes;
    bool timeMatch;
    if (!isMidnightCrossing) {
      // Обычный случай: startTime < endTime (например, 08:00 - 18:00)
      timeMatch = currentMinutes >= startMinutes && currentMinutes < endMinutes;
    } else {
      // Переход через полночь: startTime > endTime (например, 22:00 - 06:00)
      timeMatch = currentMinutes >= startMinutes || currentMinutes < endMinutes;
    }

    if (!timeMatch) {
      return false;
    }

    // Для диапазона с переходом через полночь: если мы в "послеполуночной" части
    // (currentMinutes < endMinutes), расписание началось ВЧЕРА — сравниваем с предыдущим днём.
    final DateTime dateToCheck =
        (isMidnightCrossing && currentMinutes < endMinutes)
            ? time.subtract(const Duration(days: 1))
            : time;

    // Проверка даты
    DateTime start = _parseDate(startDate);
    DateTime end = _parseDate(endDate);

    // ВАЖНО: end date должна включать ВЕСЬ день (до 23:59:59)
    // Иначе последний день расписания исключается (полночь < любое время дня)
    end = DateTime(end.year, end.month, end.day, 23, 59, 59);

    // Проверяем корректность дат
    if (end.isBefore(start)) {
      final temp = start;
      start = end;
      end = temp;
    }

    if (dateToCheck.isBefore(start) || dateToCheck.isAfter(end)) {
      return false;
    }

    // Проверка дня недели (сервер: Mon=0, Tue=1, ..., Sun=6)
    // Dart: Mon=1..Sun=7. weekday-1 → Mon=0..Sun=6
    // Для послеполуночной части: день недели тоже берём с предыдущего дня (день старта)
    int weekdayApi = dateToCheck.weekday - 1;
    bool dayMatch = days.contains(weekdayApi);

    return dayMatch;
  }

  DateTime _parseDate(String date) {
    // Поддерживаем оба формата: dd.MM.yyyy и yyyy-MM-dd (ISO 8601)
    if (date.contains('-')) {
      // ISO формат: yyyy-MM-dd
      final parts = date.split('-');
      return DateTime(
        int.parse(parts[0]),
        int.parse(parts[1]),
        int.parse(parts[2]),
      );
    }
    // Русский формат: dd.MM.yyyy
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

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'start_time': startTime,
      'end_time': endTime,
      'days': days,
      'start_date': startDate,
      'end_date': endDate,
      'tracks': tracks.map((track) => track.toJson()).toList(),
    };
  }
}

class Track {
  final int id;
  final String title;
  final String artist;
  final String url;
  final String? coverUrl;
  final int duration;
  final String? localPath;
  final String? localCoverPath;

  Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.url,
    this.coverUrl,
    required this.duration,
    this.localPath,
    this.localCoverPath,
  });

  Track copyWith({
    int? id,
    String? title,
    String? artist,
    String? url,
    String? coverUrl,
    int? duration,
    String? localPath,
    String? localCoverPath,
  }) {
    return Track(
      id: id ?? this.id,
      title: title ?? this.title,
      artist: artist ?? this.artist,
      url: url ?? this.url,
      coverUrl: coverUrl ?? this.coverUrl,
      duration: duration ?? this.duration,
      localPath: localPath ?? this.localPath,
      localCoverPath: localCoverPath ?? this.localCoverPath,
    );
  }

  factory Track.fromJson(Map<String, dynamic> json) {
    return Track(
      id: json['id'],
      title: json['title'],
      artist: json['artist'],
      url: json['url'],
      coverUrl:
          json['thumbnail'], // Исправлено: API присылает "thumbnail", а не "cover_url"
      duration: json['duration'] ?? 0,
      localPath: json['local_path'],
      localCoverPath: json['local_cover_path'],
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'title': title,
      'artist': artist,
      'url': url,
      'cover_url': coverUrl,
      'duration': duration,
      'local_path': localPath,
      'local_cover_path': localCoverPath,
    };
  }
}
