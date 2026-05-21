import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

const _repoOwner = 'ambrose-spellman';
const _repoName = 'Soundservice-MP3-player-for-Android';
const _apiUrl =
    'https://api.github.com/repos/$_repoOwner/$_repoName/releases/latest';

class UpdateInfo {
  final String version;
  final String changelog;
  final String downloadUrl;

  const UpdateInfo({
    required this.version,
    required this.changelog,
    required this.downloadUrl,
  });
}

const _ghToken = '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';

class UpdateService {
  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 30),
    headers: {
      'Authorization': 'Bearer $_ghToken',
      'Accept': 'application/vnd.github+json',
    },
  ));

  /// Возвращает true если [remote] строго новее [current] (semver).
  bool _isNewer(String current, String remote) {
    try {
      List<int> parse(String v) => v
          .replaceFirst(RegExp(r'^v'), '')
          .split('+')
          .first
          .split('.')
          .map(int.parse)
          .toList();
      final c = parse(current);
      final r = parse(remote);
      for (var i = 0; i < 3; i++) {
        final cv = i < c.length ? c[i] : 0;
        final rv = i < r.length ? r[i] : 0;
        if (rv > cv) return true;
        if (rv < cv) return false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Проверяет GitHub releases. Возвращает [UpdateInfo] если есть новая версия.
  Future<UpdateInfo?> checkForUpdate(String currentVersion) async {
    try {
      final response = await _dio.get<Map<String, dynamic>>(_apiUrl);
      final data = response.data!;
      final tag = (data['tag_name'] as String? ?? '').replaceFirst('v', '');
      if (tag.isEmpty || !_isNewer(currentVersion, tag)) return null;

      final assets = (data['assets'] as List<dynamic>? ?? []);
      String? downloadUrl;

      if (Platform.isWindows) {
        for (final a in assets) {
          final name = (a['name'] as String).toLowerCase();
          if (name.endsWith('.exe') || name.contains('setup')) {
            downloadUrl = a['browser_download_url'] as String;
            break;
          }
        }
      } else if (Platform.isAndroid) {
        for (final a in assets) {
          final name = (a['name'] as String).toLowerCase();
          if (name.endsWith('.apk')) {
            downloadUrl = a['browser_download_url'] as String;
            break;
          }
        }
      }

      if (downloadUrl == null) return null;

      return UpdateInfo(
        version: tag,
        changelog: (data['body'] as String? ?? '').trim(),
        downloadUrl: downloadUrl,
      );
    } catch (e) {
      debugPrint('[UpdateService] checkForUpdate error: $e');
      return null;
    }
  }

  /// Скачивает обновление и запускает установщик.
  /// [onProgress] — прогресс 0.0…1.0.
  Future<void> downloadAndInstall(
    UpdateInfo info, {
    void Function(double)? onProgress,
  }) async {
    final tmpDir = await getTemporaryDirectory();
    final ext = Platform.isAndroid ? 'apk' : 'exe';
    final savePath = '${tmpDir.path}${Platform.pathSeparator}ss_update.$ext';

    await _dio.download(
      info.downloadUrl,
      savePath,
      onReceiveProgress: (received, total) {
        if (total > 0) onProgress?.call(received / total);
      },
    );

    if (!File(savePath).existsSync()) {
      throw Exception('Файл обновления не найден после скачивания');
    }

    if (Platform.isWindows) {
      // Запускаем установщик detached, затем закрываем себя —
      // Inno Setup /RESTARTAPPLICATIONS перезапустит приложение после установки.
      await Process.start(
        savePath,
        ['/SILENT', '/RESTARTAPPLICATIONS'],
        runInShell: false,
        mode: ProcessStartMode.detached,
      );
      exit(0);
    } else if (Platform.isAndroid) {
      final result = await OpenFilex.open(savePath);
      if (result.type != ResultType.done) {
        throw Exception('Не удалось открыть APK: ${result.message}');
      }
    }
  }
}
