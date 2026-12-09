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
  final int? expectedAudioSize; // Ожидаемый размер аудио файла в байтах
  // Когда трек последний раз реально играл — для LRU-вытеснения при
  // превышении лимита кэша. null для треков, скачанных но ни разу не
  // сыгранных (тогда для сортировки LRU используем cachedAt как fallback).
  final DateTime? lastPlayedAt;
  // true — размер файла при скачивании совпал с Content-Length сервера,
  // т.е. файл точно целый. Тогда расхождение с длительностью из API — ошибка
  // базы, а не обрезанная загрузка, и файл НЕ удаляется (иначе трек с
  // неверной длительностью в базе перекачивался при каждом проигрывании).
  // null — скачан до этой версии или сервер не прислал Content-Length.
  final bool? audioSizeConfirmedByServer;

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
    this.expectedAudioSize,
    this.lastPlayedAt,
    this.audioSizeConfirmedByServer,
  });

  CachedTrack copyWith({DateTime? lastPlayedAt}) {
    return CachedTrack(
      id: id,
      title: title,
      artist: artist,
      url: url,
      coverUrl: coverUrl,
      duration: duration,
      audioPath: audioPath,
      coverPath: coverPath,
      cachedAt: cachedAt,
      expectedAudioSize: expectedAudioSize,
      lastPlayedAt: lastPlayedAt ?? this.lastPlayedAt,
      audioSizeConfirmedByServer: audioSizeConfirmedByServer,
    );
  }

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

  /// Проверяет, есть ли обложка (и что файл не пустой/битый).
  ///
  /// ВАЖНО: раньше проверялось только File.exists() — но до фикса в
  /// downloadAndCacheTrackWithCover() (скачивание во временный файл +
  /// валидация размера перед rename) при обрыве соединения на диске мог
  /// остаться 0-байтный/битый cover.jpg, который exists() считает валидным
  /// навсегда. У треков, скачанных ДО этого фикса, такой файл мог уже лежать
  /// в кеше — и needsCoverDownload() (см. cache_service.dart) на основе
  /// одного только exists() решал, что обложка не нужна, и никогда её не
  /// перекачивал (баг 66, часть 2 — после фикса самого скачивания старые
  /// битые файлы всё ещё не подхватывались).
  Future<bool> hasCover() async {
    if (coverPath == null) return false;
    final coverFile = File(coverPath!);
    if (!await coverFile.exists()) return false;
    try {
      return await coverFile.length() > 0;
    } catch (_) {
      return false;
    }
  }

  /// Проверяет, что аудио файл скачан полностью и не поврежден
  Future<bool> isAudioValid() async {
    final audioFile = File(audioPath);
    if (!await audioFile.exists()) return false;

    final actualSize = await audioFile.length();

    // Базовая проверка: файл не может быть пустым
    if (actualSize == 0) return false;

    // Если известен ожидаемый размер - проверяем точное совпадение
    if (expectedAudioSize != null) {
      // ВАЖНО: Для MP3 файлов допускаем небольшую погрешность (до 1% или 100KB)
      // из-за возможных различий в метаданных, но основные данные должны совпадать
      final sizeDifference = (actualSize - expectedAudioSize!).abs();
      final sizeDifferencePercent = expectedAudioSize! > 0
          ? (sizeDifference / expectedAudioSize! * 100)
          : 100.0;
      
      // Файл валиден если размер совпадает точно ИЛИ разница очень маленькая (< 1%)
      // ИЛИ разница меньше 100KB (для больших файлов)
      final isValid = sizeDifference == 0 ||
          (sizeDifferencePercent < 1.0 && sizeDifference < 102400);

      if (!isValid) {
        // Файл поврежден или неполный - размер не совпадает с ожидаемым
        // Логирование выполняется в AudioService при использовании этого метода
        return false;
      }
      return true;
    }

    // Если ожидаемый размер неизвестен - используем минимальный порог как fallback
    // (для старых треков без метаданных о размере)
    // ВАЖНО: Файл должен быть минимум 10 KB (как при скачивании)
    // Это защита от неполных или поврежденных файлов
    return actualSize >= 10240; // Минимум 10 KB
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
      expectedAudioSize: json['expected_audio_size'],
      lastPlayedAt: json['last_played_at'] != null
          ? DateTime.tryParse(json['last_played_at'])
          : null,
      audioSizeConfirmedByServer: json['audio_size_confirmed'] as bool?,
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
      'expected_audio_size': expectedAudioSize,
      'last_played_at': lastPlayedAt?.toIso8601String(),
      'audio_size_confirmed': audioSizeConfirmedByServer,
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
