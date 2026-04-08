import 'package:flutter/foundation.dart';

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
    final bool isSingleDay = startDate == endDate;

    bool timeMatch;
    if (!isMidnightCrossing) {
      timeMatch = currentMinutes >= startMinutes && currentMinutes < endMinutes;
    } else if (isSingleDay) {
      timeMatch = currentMinutes >= startMinutes;
    } else {
      timeMatch = currentMinutes >= startMinutes || currentMinutes < endMinutes;
    }

    debugPrint('[isActiveAt] $name: time=${time.hour}:${time.minute.toString().padLeft(2,'0')} '
      'cur=$currentMinutes start=$startMinutes end=$endMinutes '
      'midnight=$isMidnightCrossing singleDay=$isSingleDay timeMatch=$timeMatch');

    if (!timeMatch) {
      debugPrint('[isActiveAt] $name: FAIL — time out of range');
      return false;
    }

    final DateTime dateToCheck =
        (!isSingleDay && isMidnightCrossing && currentMinutes < endMinutes)
            ? time.subtract(const Duration(days: 1))
            : time;

    DateTime start = _parseDate(startDate);
    DateTime end = _parseDate(endDate);
    end = DateTime(end.year, end.month, end.day, 23, 59, 59);

    if (end.isBefore(start)) {
      final temp = start;
      start = end;
      end = temp;
    }

    final bool beforeStart = dateToCheck.isBefore(start);
    final bool afterEnd = dateToCheck.isAfter(end);
    debugPrint('[isActiveAt] $name: dateToCheck=$dateToCheck start=$start end=$end '
      'beforeStart=$beforeStart afterEnd=$afterEnd');

    if (beforeStart || afterEnd) {
      debugPrint('[isActiveAt] $name: FAIL — date out of range');
      return false;
    }

    if (days.isEmpty) {
      debugPrint('[isActiveAt] $name: days empty → never active → false');
      return false;
    }
    int weekdayApi = dateToCheck.weekday - 1;
    bool dayMatch = days.contains(weekdayApi);
    debugPrint('[isActiveAt] $name: weekday=${dateToCheck.weekday} api=$weekdayApi days=$days dayMatch=$dayMatch');

    if (!dayMatch) {
      debugPrint('[isActiveAt] $name: FAIL — day not in schedule');
    }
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
