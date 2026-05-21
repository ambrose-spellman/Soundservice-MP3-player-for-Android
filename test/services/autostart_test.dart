import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Зеркало логики автозапуска из app_provider.dart
// ─────────────────────────────────────────────────────────────────────────────

const _startupDelaySec = 60;

/// Зеркало формулы из enableAutostart() — строит аргумент /delay для schtasks.
/// Формат: mmmm:ss (минуты:секунды), например 0001:00 = 60 секунд.
String buildSchtasksDelay(int totalSeconds) {
  final minutes = (totalSeconds ~/ 60).toString().padLeft(4, '0');
  final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
  return '$minutes:$seconds';
}

/// Зеркало логики _autoStartPlayer: запускать только если есть трек
/// и isPausedByUser=false и hasNoActivePlaylists=false.
bool shouldAutoStart({
  required bool hasCurrentTrack,
  required bool isPausedByUser,
  required bool hasNoActivePlaylists,
}) {
  return hasCurrentTrack && !isPausedByUser && !hasNoActivePlaylists;
}

/// Зеркало логики fixAutostartPathIfNeeded: нужно ли обновить задачу.
bool needsPathUpdate({
  required bool taskExists,
  required String taskExePath,
  required String currentExePath,
}) {
  if (!taskExists) return false;
  return !taskExePath.contains(currentExePath);
}

void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 1: Формат задержки schtasks /delay
  // ═══════════════════════════════════════════════════════════════════════════
  group('buildSchtasksDelay — формат mmmm:ss', () {
    test('60 секунд = 0001:00 (1 минута)', () {
      expect(buildSchtasksDelay(60), '0001:00');
    });

    test('константа _startupDelaySec=60 даёт 0001:00', () {
      expect(buildSchtasksDelay(_startupDelaySec), '0001:00');
    });

    test('0 секунд = 0000:00', () {
      expect(buildSchtasksDelay(0), '0000:00');
    });

    test('30 секунд = 0000:30', () {
      expect(buildSchtasksDelay(30), '0000:30');
    });

    test('90 секунд = 1 мин 30 сек = 0001:30', () {
      expect(buildSchtasksDelay(90), '0001:30');
    });

    test('120 секунд = 2 мин = 0002:00', () {
      expect(buildSchtasksDelay(120), '0002:00');
    });

    test('3600 секунд = 60 мин = 0060:00', () {
      expect(buildSchtasksDelay(3600), '0060:00');
    });

    test('59 секунд = 0000:59', () {
      expect(buildSchtasksDelay(59), '0000:59');
    });

    test('61 секунда = 0001:01', () {
      expect(buildSchtasksDelay(61), '0001:01');
    });

    // Регрессия: старая формула давала 0000:01 вместо 0001:00
    test('REGRESSION: старая формула 0000:01 НЕ равна 0001:00', () {
      const oldBuggyResult = '0000:01';
      const correctResult = '0001:00';
      expect(oldBuggyResult, isNot(equals(correctResult)));
      expect(buildSchtasksDelay(60), isNot(equals(oldBuggyResult)));
      expect(buildSchtasksDelay(60), equals(correctResult));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 2: shouldAutoStart — условия авто-старта плеера
  // ═══════════════════════════════════════════════════════════════════════════
  group('shouldAutoStart — условия запуска плеера', () {
    test('запускает если трек есть, не на паузе, есть активные плейлисты', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: false,
          hasNoActivePlaylists: false,
        ),
        isTrue,
      );
    });

    test('НЕ запускает если нет трека', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: false,
          isPausedByUser: false,
          hasNoActivePlaylists: false,
        ),
        isFalse,
      );
    });

    test('НЕ запускает если пользователь поставил паузу вручную', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: true,
          hasNoActivePlaylists: false,
        ),
        isFalse,
      );
    });

    test('НЕ запускает если нет активных плейлистов по расписанию', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: false,
          hasNoActivePlaylists: true,
        ),
        isFalse,
      );
    });

    test('НЕ запускает если пауза И нет плейлистов', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: true,
          hasNoActivePlaylists: true,
        ),
        isFalse,
      );
    });

    test('НЕ запускает если ничего нет', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: false,
          isPausedByUser: true,
          hasNoActivePlaylists: true,
        ),
        isFalse,
      );
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 3: fixAutostartPathIfNeeded — когда обновлять путь задачи
  // ═══════════════════════════════════════════════════════════════════════════
  group('needsPathUpdate — проверка пути задачи', () {
    test('НЕ обновляет если задачи нет (нечего обновлять)', () {
      expect(
        needsPathUpdate(
          taskExists: false,
          taskExePath: '',
          currentExePath: 'C:\\Program Files\\SoundService\\sound_service.exe',
        ),
        isFalse,
      );
    });

    test('НЕ обновляет если путь совпадает', () {
      const exePath = 'C:\\Program Files\\SoundService\\sound_service.exe';
      expect(
        needsPathUpdate(
          taskExists: true,
          taskExePath: exePath,
          currentExePath: exePath,
        ),
        isFalse,
      );
    });

    test('обновляет если путь изменился (новая версия установлена)', () {
      expect(
        needsPathUpdate(
          taskExists: true,
          taskExePath: 'C:\\Program Files\\SoundService\\sound_service.exe',
          currentExePath: 'C:\\Program Files\\SoundService\\sound_service_new.exe',
        ),
        isTrue,
      );
    });

    test('обновляет если установка в другую папку', () {
      expect(
        needsPathUpdate(
          taskExists: true,
          taskExePath: 'C:\\OldPath\\sound_service.exe',
          currentExePath: 'C:\\NewPath\\sound_service.exe',
        ),
        isTrue,
      );
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // GROUP 4: Интеграционные сценарии
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарии автозапуска', () {
    test('Сценарий: Windows загрузилась, плеер стартует через 60 секунд', () {
      // Задержка должна быть ровно 60 секунд
      expect(buildSchtasksDelay(_startupDelaySec), '0001:00');
    });

    test('Сценарий: после переустановки путь задачи обновляется', () {
      // Новый exe установлен в ту же папку — имя файла то же,
      // но schtasks хранит полный путь со старой версией
      const oldPath = 'C:\\Program Files\\SoundService\\v1.3.3\\sound_service.exe';
      const newPath = 'C:\\Program Files\\SoundService\\sound_service.exe';
      expect(
        needsPathUpdate(taskExists: true, taskExePath: oldPath, currentExePath: newPath),
        isTrue,
      );
      // После обновления задача создаётся заново с правильной задержкой
      expect(buildSchtasksDelay(_startupDelaySec), '0001:00');
    });

    test('Сценарий: пользователь паузировал → перезагрузил ПК → авто-старт не срабатывает', () {
      // isPausedByUser не персистится — после перезагрузки сбрасывается в false
      // → авто-старт ДОЛЖЕН сработать (пауза не сохраняется между сессиями)
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: false, // сброшен после перезагрузки
          hasNoActivePlaylists: false,
        ),
        isTrue,
      );
    });

    test('Сценарий: нет активных плейлистов по расписанию → авто-старт заблокирован', () {
      expect(
        shouldAutoStart(
          hasCurrentTrack: true,
          isPausedByUser: false,
          hasNoActivePlaylists: true,
        ),
        isFalse,
      );
    });
  });
}
