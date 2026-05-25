import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'github_token.dart';

const _repoOwner = 'ambrose-spellman';
const _repoName = 'Soundservice-MP3-player-for-Android';
// Scan recent releases (newest first) so we can pick the newest one that
// actually ships a binary for THIS platform — see checkForUpdate.
const _releasesUrl =
    'https://api.github.com/repos/$_repoOwner/$_repoName/releases?per_page=100';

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

class UpdateService {
  final Dio _dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 10),
    receiveTimeout: const Duration(seconds: 30),
    headers: {
      'Accept': 'application/vnd.github+json',
      // Auth is only needed while the releases repo is private. The client
      // only ever READS, so this token must be a read-only PAT. If you make
      // the releases repo public, set githubToken to '' — then no token ships.
      if (githubToken.isNotEmpty) 'Authorization': 'Bearer $githubToken',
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

  /// Returns the GitHub asset-download URL for the current platform inside
  /// [assets], or null if this release ships no binary for this platform.
  ///
  /// The presence of a platform's asset is the signal "this release targets
  /// that platform": a Windows-only release carries just the .exe, so Android
  /// devices find no .apk and skip it (and vice-versa).
  String? _platformDownloadUrl(List<dynamic> assets) {
    bool matchesPlatform(String name) {
      final n = name.toLowerCase();
      if (Platform.isWindows) return n.endsWith('.exe') || n.contains('setup');
      if (Platform.isAndroid) return n.endsWith('.apk');
      return false;
    }

    for (final a in assets) {
      final name = a['name'] as String? ?? '';
      if (matchesPlatform(name)) {
        return 'https://api.github.com/repos/$_repoOwner/$_repoName/releases/assets/${a['id']}';
      }
    }
    return null;
  }

  Future<UpdateInfo?> checkForUpdate(String currentVersion) async {
    try {
      final response = await _dio.get<List<dynamic>>(_releasesUrl);
      final releases = response.data ?? [];

      // Pick the newest published release (by semver) that ships a binary for
      // THIS platform. Releases carrying only another platform's asset are
      // skipped — that is how a Windows-only release stays off Android (and
      // vice-versa) while the shared version number keeps marching forward.
      // Scanning the whole list (not just /releases/latest) means a device
      // that was offline during its platform's release still finds it later,
      // even if an unrelated platform shipped a newer release in between.
      String? bestVersion;
      String? bestChangelog;
      String? bestDownloadUrl;

      for (final r in releases) {
        if (r is! Map) continue;
        if (r['draft'] == true || r['prerelease'] == true) continue;

        final tag = (r['tag_name'] as String? ?? '').replaceFirst('v', '');
        if (tag.isEmpty) continue;

        final assets = (r['assets'] as List<dynamic>? ?? []);
        final url = _platformDownloadUrl(assets);
        if (url == null) continue; // no binary for this platform here

        if (bestVersion == null || _isNewer(bestVersion, tag)) {
          bestVersion = tag;
          bestChangelog = (r['body'] as String? ?? '').trim();
          bestDownloadUrl = url;
        }
      }

      if (bestVersion == null || !_isNewer(currentVersion, bestVersion)) {
        return null;
      }

      return UpdateInfo(
        version: bestVersion,
        changelog: bestChangelog ?? '',
        downloadUrl: bestDownloadUrl!,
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
          if (githubToken.isNotEmpty) {
            req.headers.add('Authorization', 'Bearer $githubToken');
          }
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
