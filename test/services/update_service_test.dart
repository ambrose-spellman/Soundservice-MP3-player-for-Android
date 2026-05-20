import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Зеркало логики UpdateService._isNewer и _selectAsset
// (приватные методы, поэтому тестируем через дублированную чистую функцию)
// ─────────────────────────────────────────────────────────────────────────────

/// Копия UpdateService._isNewer
bool isNewer(String current, String remote) {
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

/// Копия логики выбора ассета для Windows
String? selectWindowsAsset(List<Map<String, String>> assets) {
  for (final a in assets) {
    final name = (a['name'] ?? '').toLowerCase();
    if (name.endsWith('.exe') || name.contains('setup')) {
      return a['browser_download_url'];
    }
  }
  return null;
}

/// Копия логики выбора ассета для Android
String? selectAndroidAsset(List<Map<String, String>> assets) {
  for (final a in assets) {
    final name = (a['name'] ?? '').toLowerCase();
    if (name.endsWith('.apk')) {
      return a['browser_download_url'];
    }
  }
  return null;
}

void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Сравнение версий — isNewer()
  // ═══════════════════════════════════════════════════════════════════════════
  group('isNewer — сравнение semver', () {
    test('remote > current по патч-версии', () {
      expect(isNewer('1.0.0', '1.0.1'), isTrue);
    });

    test('remote > current по минор-версии', () {
      expect(isNewer('1.0.0', '1.1.0'), isTrue);
    });

    test('remote > current по мажор-версии', () {
      expect(isNewer('1.0.0', '2.0.0'), isTrue);
    });

    test('remote == current → false (обновления нет)', () {
      expect(isNewer('1.0.0', '1.0.0'), isFalse);
    });

    test('remote < current → false (откат)', () {
      expect(isNewer('1.1.0', '1.0.9'), isFalse);
    });

    test('remote < current по мажору → false', () {
      expect(isNewer('2.0.0', '1.9.9'), isFalse);
    });

    test('тег с префиксом v обрезается корректно', () {
      expect(isNewer('1.0.0', 'v1.1.0'), isTrue);
      expect(isNewer('v1.0.0', '1.1.0'), isTrue);
      expect(isNewer('v1.0.0', 'v1.1.0'), isTrue);
    });

    test('build-number (+N) игнорируется при сравнении', () {
      // 1.0.0+5 vs 1.0.0+10 → одинаковая версия
      expect(isNewer('1.0.0+5', '1.0.0+10'), isFalse);
      // 1.0.0+5 vs 1.0.1 → есть обновление
      expect(isNewer('1.0.0+5', '1.0.1'), isTrue);
    });

    test('некорректный формат → false (не крашится)', () {
      expect(isNewer('1.0.0', 'invalid'), isFalse);
      expect(isNewer('bad', '1.0.0'), isFalse);
      expect(isNewer('', '1.0.0'), isFalse);
    });

    test('минорная версия выше при равном майоре', () {
      expect(isNewer('1.0.9', '1.1.0'), isTrue);
    });

    test('патч выше при равных майоре и миноре', () {
      expect(isNewer('1.1.0', '1.1.1'), isTrue);
    });

    test('10.x не путается с 9.x (двузначные цифры)', () {
      expect(isNewer('1.9.0', '1.10.0'), isTrue);
      expect(isNewer('1.10.0', '1.9.0'), isFalse);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: Выбор ассета — Windows (.exe / setup)
  // ═══════════════════════════════════════════════════════════════════════════
  group('selectWindowsAsset — выбор .exe ассета', () {
    test('находит ассет по расширению .exe', () {
      final assets = [
        {'name': 'SoundService_Setup_1.1.0.exe', 'browser_download_url': 'https://example.com/setup.exe'},
        {'name': 'source.zip', 'browser_download_url': 'https://example.com/source.zip'},
      ];
      expect(selectWindowsAsset(assets), 'https://example.com/setup.exe');
    });

    test('находит ассет по слову "setup" в имени', () {
      final assets = [
        {'name': 'soundservice-setup-1.1.0', 'browser_download_url': 'https://example.com/ss-setup'},
      ];
      expect(selectWindowsAsset(assets), 'https://example.com/ss-setup');
    });

    test('регистронезависимый поиск — EXE в верхнем регистре', () {
      final assets = [
        {'name': 'SoundService.EXE', 'browser_download_url': 'https://example.com/ss.exe'},
      ];
      expect(selectWindowsAsset(assets), 'https://example.com/ss.exe');
    });

    test('возвращает null если нет подходящего ассета', () {
      final assets = [
        {'name': 'source.tar.gz', 'browser_download_url': 'https://example.com/src.tar.gz'},
        {'name': 'app.apk', 'browser_download_url': 'https://example.com/app.apk'},
      ];
      expect(selectWindowsAsset(assets), isNull);
    });

    test('возвращает первый подходящий если их несколько', () {
      final assets = [
        {'name': 'setup_v1.exe', 'browser_download_url': 'https://example.com/first.exe'},
        {'name': 'setup_v2.exe', 'browser_download_url': 'https://example.com/second.exe'},
      ];
      expect(selectWindowsAsset(assets), 'https://example.com/first.exe');
    });

    test('пустой список → null', () {
      expect(selectWindowsAsset([]), isNull);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: Выбор ассета — Android (.apk)
  // ═══════════════════════════════════════════════════════════════════════════
  group('selectAndroidAsset — выбор .apk ассета', () {
    test('находит ассет по расширению .apk', () {
      final assets = [
        {'name': 'soundservice-1.1.0.apk', 'browser_download_url': 'https://example.com/app.apk'},
        {'name': 'setup.exe', 'browser_download_url': 'https://example.com/setup.exe'},
      ];
      expect(selectAndroidAsset(assets), 'https://example.com/app.apk');
    });

    test('регистронезависимый поиск — APK в верхнем регистре', () {
      final assets = [
        {'name': 'SoundService.APK', 'browser_download_url': 'https://example.com/app.apk'},
      ];
      expect(selectAndroidAsset(assets), 'https://example.com/app.apk');
    });

    test('возвращает null если нет .apk', () {
      final assets = [
        {'name': 'setup.exe', 'browser_download_url': 'https://example.com/setup.exe'},
      ];
      expect(selectAndroidAsset(assets), isNull);
    });

    test('пустой список → null', () {
      expect(selectAndroidAsset([]), isNull);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: Интеграционные сценарии
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии авто-обновления', () {
    test('Сценарий: клиент на 1.0.0, в GitHub Release 1.1.0 — обновление доступно', () {
      expect(isNewer('1.0.0', '1.1.0'), isTrue);
      final url = selectWindowsAsset([
        {'name': 'SoundService_Setup_1.1.0.exe', 'browser_download_url': 'https://example.com/setup.exe'},
      ]);
      expect(url, isNotNull);
    });

    test('Сценарий: клиент уже на последней версии — обновление не показывается', () {
      expect(isNewer('1.1.0', '1.1.0'), isFalse);
    });

    test('Сценарий: в релизе только .tar.gz — Windows не получит обновление', () {
      final assets = [
        {'name': 'source.tar.gz', 'browser_download_url': 'https://example.com/src.tar.gz'},
      ];
      expect(selectWindowsAsset(assets), isNull);
    });

    test('Сценарий: релиз содержит оба файла — Windows берёт .exe, Android берёт .apk', () {
      final assets = [
        {'name': 'SoundService_1.1.0.exe', 'browser_download_url': 'https://example.com/win.exe'},
        {'name': 'SoundService_1.1.0.apk', 'browser_download_url': 'https://example.com/android.apk'},
      ];
      expect(selectWindowsAsset(assets), 'https://example.com/win.exe');
      expect(selectAndroidAsset(assets), 'https://example.com/android.apk');
    });

    test('Сценарий: тег GitHub с v-префиксом корректно распознаётся', () {
      // GitHub создаёт теги как "v1.1.0", наш код делает replaceFirst('v', '')
      expect(isNewer('1.0.0', 'v1.1.0'), isTrue);
      expect(isNewer('1.1.0', 'v1.1.0'), isFalse);
    });
  });
}
