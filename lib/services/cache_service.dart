import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'package:path/path.dart';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart'; // Добавляем этот импорт
import '../models/playlist.dart';

class CacheService {
  static Database? _database;
  static const String _tableName = 'playlists';

  // Map для отслеживания текущих скачиваний треков
  final Map<int, bool> _downloadingTracks = {}; // trackId -> isDownloading

  // Stream для уведомления об изменении статуса скачивания
  final StreamController<Map<int, bool>> _downloadStatusController =
      StreamController<Map<int, bool>>.broadcast();

  Stream<Map<int, bool>> get downloadStatusStream =>
      _downloadStatusController.stream;

  Future<Database> get database async {
    if (_database != null) return _database!;
    _database = await _initDatabase();
    return _database!;
  }

  Future<Database> _initDatabase() async {
    String path = join(await getDatabasesPath(), 'music_player.db');
    return await openDatabase(
      path,
      version: 1,
      onCreate: (Database db, int version) async {
        await db.execute('''
          CREATE TABLE $_tableName (
            id INTEGER PRIMARY KEY,
            name TEXT,
            start_time TEXT,
            end_time TEXT,
            days TEXT,
            start_date TEXT,
            end_date TEXT,
            tracks TEXT
          )
        ''');
      },
    );
  }

  Future<void> cachePlaylists(List<Playlist> playlists) async {
    final db = await database;
    await db.transaction((txn) async {
      // Очищаем старые данные
      await txn.delete(_tableName);

      // Сохраняем новые плейлисты
      for (Playlist playlist in playlists) {
        await txn.insert(_tableName, {
          'id': playlist.id,
          'name': playlist.name,
          'start_time': playlist.startTime,
          'end_time': playlist.endTime,
          'days': jsonEncode(playlist.days),
          'start_date': playlist.startDate,
          'end_date': playlist.endDate,
          'tracks': _tracksToJson(playlist.tracks),
        });
      }
    });
  }

  Future<List<Playlist>> getCachedPlaylists() async {
    final db = await database;
    final List<Map<String, dynamic>> maps = await db.query(_tableName);

    return maps.map((map) {
      return Playlist(
        id: map['id'],
        name: map['name'],
        startTime: map['start_time'],
        endTime: map['end_time'],
        days: map['days'] != null
            ? List<int>.from(jsonDecode(map['days']))
            : <int>[],
        startDate: map['start_date'] ?? '01.01.1970',
        endDate: map['end_date'] ?? '31.12.2099',
        tracks: _tracksFromJson(map['tracks']),
      );
    }).toList();
  }

  Future<void> clearCache() async {
    final db = await database;
    await db.delete(_tableName);
  }

  String _tracksToJson(List<Track> tracks) {
    return jsonEncode(tracks.map((track) => track.toJson()).toList());
  }

  List<Track> _tracksFromJson(String tracksJson) {
    try {
      final List<dynamic> tracksList = jsonDecode(tracksJson);
      return tracksList.map((track) => Track.fromJson(track)).toList();
    } catch (e) {
      return [];
    }
  }

  /// Скачивает аудиофайл по url, если его нет локально, и возвращает путь к файлу
  Future<String?> downloadAndCacheAudio(
    String url,
    int trackId, {
    int maxRetries = 3,
  }) async {
    // Проверяем, скачан ли уже файл
    final dir = await getApplicationDocumentsDirectory();
    final filePath = join(dir.path, 'audio_cache', '$trackId.mp3');
    final file = File(filePath);

    if (await file.exists()) {
      return filePath;
    }

    // Помечаем трек как скачиваемый
    _downloadingTracks[trackId] = true;
    _downloadStatusController.add(Map.from(_downloadingTracks));

    for (int attempt = 1; attempt <= maxRetries; attempt++) {
      try {
        // Создаём папку, если нужно
        await file.parent.create(recursive: true);

        // Скачиваем файл с таймаутом
        final dio = Dio();
        dio.options.connectTimeout = const Duration(seconds: 30);
        dio.options.receiveTimeout = const Duration(seconds: 60);

        await dio.download(url, filePath);

        // Проверяем, что файл скачался
        if (await file.exists() && await file.length() > 0) {
          // Убираем трек из списка скачиваемых
          _downloadingTracks.remove(trackId);
          _downloadStatusController.add(Map.from(_downloadingTracks));
          return filePath;
        } else {
          throw Exception('Файл не скачался или пустой');
        }
      } catch (e) {
        debugPrint('Попытка $attempt скачивания аудио $trackId: $e');
        if (attempt == maxRetries) {
          debugPrint(
            'Не удалось скачать аудио $trackId после $maxRetries попыток',
          );
          // Убираем трек из списка скачиваемых
          _downloadingTracks.remove(trackId);
          _downloadStatusController.add(Map.from(_downloadingTracks));
          return null;
        }
        // Ждем перед следующей попыткой
        await Future.delayed(Duration(seconds: attempt * 2));
      }
    }

    // Убираем трек из списка скачиваемых
    _downloadingTracks.remove(trackId);
    _downloadStatusController.add(Map.from(_downloadingTracks));
    return null;
  }

  /// Скачивает обложку по url, если её нет локально, и возвращает путь к файлу
  Future<String?> downloadAndCacheCover(String url, int trackId) async {
    try {
      final dir = await getApplicationDocumentsDirectory();
      final filePath = join(dir.path, 'cover_cache', '$trackId.jpg');
      final file = File(filePath);
      if (await file.exists()) {
        print('[CacheService] Обложка уже существует: $filePath');
        return filePath;
      }
      // Создаём папку, если нужно
      await file.parent.create(recursive: true);
      print('[CacheService] Скачиваем обложку: $url -> $filePath');
      // Скачиваем файл
      final dio = Dio();
      await dio.download(url, filePath);
      print('[CacheService] Обложка успешно скачана: $filePath');
      return filePath;
    } catch (e) {
      print('[CacheService] Ошибка скачивания обложки: $e');
      return null;
    }
  }

  // Получение локального пути для трека
  Future<String?> getTrackLocalPath(int trackId) async {
    try {
      final directory = await getApplicationDocumentsDirectory();

      debugPrint('[CacheService] Looking for track $trackId in cache...');

      // Проверяем несколько возможных папок
      final possibleDirs = [
        join(directory.path, 'tracks'),
        join(directory.path, 'audio_cache'),
        join(directory.path, 'app_flutter', 'audio_cache'),
      ];

      for (final dirPath in possibleDirs) {
        final tracksDir = Directory(dirPath);
        if (await tracksDir.exists()) {
          debugPrint('[CacheService] Checking directory: $dirPath');
          final files = await tracksDir.list().toList();
          debugPrint('[CacheService] Found ${files.length} files in $dirPath');

          for (final file in files) {
            if (file is File && file.path.contains('$trackId')) {
              debugPrint('[CacheService] Found local file: ${file.path}');
              return file.path;
            }
          }

          // Дополнительный поиск по расширению .mp3
          for (final file in files) {
            if (file is File && file.path.endsWith('.mp3')) {
              debugPrint('[CacheService] Found MP3 file: ${file.path}');
              // Можно добавить дополнительную логику проверки
            }
          }
        } else {
          debugPrint('[CacheService] Directory does not exist: $dirPath');
        }
      }

      debugPrint('[CacheService] No local file found for track $trackId');
      return null;
    } catch (e) {
      debugPrint('[CacheService] Error getting track local path: $e');
      return null;
    }
  }

  // Проверка существования локального файла
  Future<bool> hasLocalFile(int trackId) async {
    final localPath = await getTrackLocalPath(trackId);
    if (localPath != null) {
      final file = File(localPath);
      return await file.exists();
    }
    return false;
  }

  // Получение всех локальных файлов для отладки
  Future<List<String>> getAllLocalFiles() async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      final possibleDirs = [
        join(directory.path, 'tracks'),
        join(directory.path, 'audio_cache'),
        join(directory.path, 'app_flutter', 'audio_cache'),
      ];

      List<String> allFiles = [];

      for (final dirPath in possibleDirs) {
        final tracksDir = Directory(dirPath);
        if (await tracksDir.exists()) {
          final files = await tracksDir.list().toList();
          for (final file in files) {
            if (file is File && file.path.endsWith('.mp3')) {
              allFiles.add(file.path);
            }
          }
        }
      }

      debugPrint('[CacheService] Found ${allFiles.length} local audio files:');
      for (final file in allFiles) {
        debugPrint('[CacheService] - $file');
      }

      return allFiles;
    } catch (e) {
      debugPrint('[CacheService] Error getting all local files: $e');
      return [];
    }
  }

  // Проверка, скачивается ли трек в данный момент
  bool isTrackDownloading(int trackId) {
    return _downloadingTracks[trackId] ?? false;
  }

  // Получение всех скачиваемых треков
  Map<int, bool> getDownloadingTracks() {
    return Map.from(_downloadingTracks);
  }

  // Очистка ресурсов
  void dispose() {
    _downloadStatusController.close();
  }
}
