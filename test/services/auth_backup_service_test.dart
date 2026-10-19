// Regression tests for AuthBackupService — an independent backup of
// auth_code/auth_token, separate from SharedPreferences.
//
// Root cause: SharedPreferences on Windows stores everything in one
// shared_preferences.json file, rewritten whole on every setString(). A
// real client log showed the app restarting straight into "savedCode=null"
// after "SharedPreferences pre-warm timeout/error: FormatException:
// Unexpected character (at character 1)" — the file got corrupted (almost
// certainly the process was killed mid-write) and the existing recovery
// path (delete + recreate empty) wiped the saved auth code along with it.
// From the client's side this looked exactly like being force-logged-out
// ("выкинуло код безопасности") even though the server never sent a single
// 401 — confirmed by grepping the log for any unauthorized/401 signal and
// finding none.
//
// AuthBackupService writes code+token to a small separate file via
// temp-file + rename (same atomic pattern CacheService already uses for
// track downloads), so AppProvider.initialize() can restore the code
// without the user re-typing it even if shared_preferences.json is lost.
//
// Pure local-filesystem logic (no network, no SharedPreferences platform
// channel) — real temp directories, following this repo's established
// CacheService test convention.

import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sound_service/services/auth_backup_service.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('auth_backup_');
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  group('AuthBackupService', () {
    test('load returns null when no backup file exists yet', () async {
      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result, isNull);
    });

    test('save then load round-trips code and token', () async {
      await AuthBackupService.save(
        code: 'ABC123',
        token: 'tok-xyz',
        cacheDir: tempDir,
      );

      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result, isNotNull);
      expect(result!.code, 'ABC123');
      expect(result.token, 'tok-xyz');
    });

    test('save with no token still round-trips the code', () async {
      await AuthBackupService.save(code: 'NOTOKEN', cacheDir: tempDir);

      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result, isNotNull);
      expect(result!.code, 'NOTOKEN');
      expect(result.token, isNull);
    });

    test('save writes atomically — no .tmp file left behind on success', () async {
      await AuthBackupService.save(code: 'ATOMIC', cacheDir: tempDir);

      final tempFile = File(p.join(tempDir.path, 'auth_backup.json.tmp'));
      expect(await tempFile.exists(), isFalse);
    });

    test('a second save overwrites the first (e.g. re-login with a new code)',
        () async {
      await AuthBackupService.save(code: 'OLD', token: 'old-tok', cacheDir: tempDir);
      await AuthBackupService.save(code: 'NEW', token: 'new-tok', cacheDir: tempDir);

      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result!.code, 'NEW');
      expect(result.token, 'new-tok');
    });

    test('clear removes the backup — load returns null afterward', () async {
      await AuthBackupService.save(code: 'TOCLEAR', cacheDir: tempDir);
      expect(await AuthBackupService.load(cacheDir: tempDir), isNotNull);

      await AuthBackupService.clear(cacheDir: tempDir);

      expect(await AuthBackupService.load(cacheDir: tempDir), isNull,
          reason: 'a real logout must not leave a code that gets silently restored next launch');
    });

    test('clear is a no-op (does not throw) when no backup exists', () async {
      await AuthBackupService.clear(cacheDir: tempDir);
      // No exception — that's the assertion.
    });

    test('load returns null for a corrupt backup file (matches the exact failure mode this guards against)',
        () async {
      final file = File(p.join(tempDir.path, 'auth_backup.json'));
      await file.writeAsString(''); // empty file — the real FormatException trigger

      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result, isNull);
    });

    test('load returns null when the file has an empty auth_code', () async {
      final file = File(p.join(tempDir.path, 'auth_backup.json'));
      await file.writeAsString(jsonEncode({'auth_code': '', 'auth_token': 'x'}));

      final result = await AuthBackupService.load(cacheDir: tempDir);
      expect(result, isNull);
    });
  });
}
