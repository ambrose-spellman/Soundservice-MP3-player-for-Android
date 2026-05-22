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
            final id = a['id'];
            downloadUrl = 'https://api.github.com/repos/$_repoOwner/$_repoName/releases/assets/$id';
            break;
          }
        }
      } else if (Platform.isAndroid) {
        for (final a in assets) {
          final name = (a['name'] as String).toLowerCase();
          if (name.endsWith('.apk')) {
            final id = a['id'];
            downloadUrl = 'https://api.github.com/repos/$_repoOwner/$_repoName/releases/assets/$id';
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

  /// Downloads a file following GitHub→S3 redirects without leaking the
  /// Authorization header to S3 (which causes 403 InvalidArgument from S3).
  Future<void> _downloadFile(
    String url,
    String savePath,
    void Function(double)? onProgress,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      var currentUrl = url;
      HttpClientResponse? response;

      for (int hop = 0; hop < 10; hop++) {
        final uri = Uri.parse(currentUrl);
        final req = await client.getUrl(uri);

        // Add auth only for GitHub domains — not for S3 / objects.githubusercontent.com
        if (uri.host.endsWith('github.com')) {
          req.headers.add('Authorization', 'Bearer $_ghToken');
          req.headers.add('Accept', 'application/octet-stream');
        }

        final resp = await req.close();

        if (resp.statusCode >= 200 && resp.statusCode < 300) {
          response = resp;
          break;
        } else if (resp.statusCode >= 300 && resp.statusCode < 400) {
          final location = resp.headers.value(HttpHeaders.locationHeader);
          if (location == null) {
            throw Exception('HTTP ${resp.statusCode}: no Location header');
          }
          await resp.drain<void>();
          currentUrl = location;
        } else {
          await resp.drain<void>();
          throw Exception('HTTP ${resp.statusCode}');
        }
      }

      if (response == null) throw Exception('Too many redirects');

      final contentLength = response.contentLength;
      final sink = File(savePath).openWrite();
      int received = 0;

      try {
        await for (final chunk in response) {
          sink.add(chunk);
          received += chunk.length;
          if (contentLength > 0) onProgress?.call(received / contentLength);
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      client.close();
    }
  }

  Future<void> downloadAndInstall(
    UpdateInfo info, {
    void Function(double)? onProgress,
  }) async {
    final tmpDir = await getTemporaryDirectory();
    final ext = Platform.isAndroid ? 'apk' : 'exe';
    final savePath = '${tmpDir.path}${Platform.pathSeparator}ss_update.$ext';

    await _downloadFile(info.downloadUrl, savePath, onProgress);

    if (!File(savePath).existsSync()) {
      throw Exception('Файл обновления не найден после скачивания');
    }

    if (Platform.isWindows) {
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
