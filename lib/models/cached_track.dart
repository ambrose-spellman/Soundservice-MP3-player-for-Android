import 'dart:convert';
import 'dart:io';

class CachedTrack {
  final int id;
  final String title;
  final String artist;
  final String url;
  final String? coverUrl;
  final int duration;
  final String audioPath;
  final String? coverPath;
  final DateTime cachedAt;

  CachedTrack({
    required this.id,
    required this.title,
    required this.artist,
    required this.url,
    this.coverUrl,
    required this.duration,
    required this.audioPath,
    this.coverPath,
    required this.cachedAt,
  });

  /// Проверяет, есть ли все файлы трека в кеше
  Future<bool> isFullyCached() async {
    final audioFile = File(audioPath);
    final audioExists = await audioFile.exists();

    bool coverExists = true;
    if (coverPath != null) {
      final coverFile = File(coverPath!);
      coverExists = await coverFile.exists();
    }

    return audioExists && coverExists;
  }

  /// Проверяет, есть ли аудио файл
  Future<bool> hasAudio() async {
    final audioFile = File(audioPath);
    return await audioFile.exists();
  }

  /// Проверяет, есть ли обложка
  Future<bool> hasCover() async {
    if (coverPath == null) return false;
    final coverFile = File(coverPath!);
    return await coverFile.exists();
  }

  /// Получает размер кеша в байтах
  Future<int> getCacheSize() async {
    int totalSize = 0;

    final audioFile = File(audioPath);
    if (await audioFile.exists()) {
      totalSize += await audioFile.length();
    }

    if (coverPath != null) {
      final coverFile = File(coverPath!);
      if (await coverFile.exists()) {
        totalSize += await coverFile.length();
      }
    }

    return totalSize;
  }

  factory CachedTrack.fromJson(Map<String, dynamic> json) {
    return CachedTrack(
      id: json['id'],
      title: json['title'],
      artist: json['artist'],
      url: json['url'],
      coverUrl: json['cover_url'],
      duration: json['duration'],
      audioPath: json['audio_path'],
      coverPath: json['cover_path'],
      cachedAt: DateTime.parse(json['cached_at']),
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
      'audio_path': audioPath,
      'cover_path': coverPath,
      'cached_at': cachedAt.toIso8601String(),
    };
  }

  /// Сохраняет метаданные в файл
  Future<void> saveMetadata(String metadataPath) async {
    final metadataFile = File(metadataPath);
    await metadataFile.writeAsString(jsonEncode(toJson()));
  }

  /// Загружает метаданные из файла
  static Future<CachedTrack?> loadMetadata(String metadataPath) async {
    try {
      final metadataFile = File(metadataPath);
      if (!await metadataFile.exists()) return null;

      final jsonString = await metadataFile.readAsString();
      final json = jsonDecode(jsonString);
      return CachedTrack.fromJson(json);
    } catch (e) {
      return null;
    }
  }
}
