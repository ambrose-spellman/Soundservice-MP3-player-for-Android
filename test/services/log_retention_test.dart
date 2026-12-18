// Фиксирует: удаление старых логов шло только при запуске плеера, а точки
// работают неделями без перезапуска — логи по возрасту не удалялись вовсе,
// а один шумный день (свежая установка, зацикливание) мог вытеснить по
// общему лимиту вчерашний лог, нужный для разбора. Теперь: хранятся 7 дней,
// последние двое суток защищены от лимита (AppLogger.selectLogsToDelete).

import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/log_service.dart';

const _mb = 1024 * 1024;
final _now = DateTime(2026, 12, 18, 14, 0);

String _f(String day, [int part = 1]) => AppLogger.partFileName(day, part);

void main() {
  test('logs older than 7 days are deleted, the last 7 are kept', () {
    final doomed = AppLogger.selectLogsToDelete(
      sizes: {
        _f('2026-12-11'): _mb, // 8-й день назад
        _f('2026-12-12'): _mb, // 7-й день (включая сегодня) — остаётся
        _f('2026-12-18'): _mb,
      },
      now: _now,
      currentPath: _f('2026-12-18'),
    );
    expect(doomed, [_f('2026-12-11')]);
  });

  test('over the total limit: days 3-7 go first, the last 2 days stay', () {
    final doomed = AppLogger.selectLogsToDelete(
      sizes: {
        _f('2026-12-14'): 30 * _mb,
        _f('2026-12-15'): 30 * _mb,
        _f('2026-12-16'): 20 * _mb, // позавчера — защищён
        _f('2026-12-17'): 20 * _mb, // вчера — защищён
        _f('2026-12-18'): 10 * _mb,
      },
      now: _now,
      currentPath: _f('2026-12-18'),
    );
    expect(doomed, [_f('2026-12-14')]);
  });

  test('a noisy day cannot fill the disk: recent days capped at 60 MB, '
      'the current file survives', () {
    final today = [for (var p = 1; p <= 20; p++) _f('2026-12-18', p)];
    final doomed = AppLogger.selectLogsToDelete(
      sizes: {
        _f('2026-12-17'): 10 * _mb,
        for (final p in today) p: 4 * _mb,
      },
      now: _now,
      currentPath: today.last,
    );
    expect(doomed.first, _f('2026-12-17'));
    expect(doomed, isNot(contains(today.last)));
    expect(doomed.length, 1 + 5); // 90 МБ → ≤ 60 МБ
  });

  test('normal week fits — nothing is deleted', () {
    final doomed = AppLogger.selectLogsToDelete(
      sizes: {
        for (var d = 12; d <= 18; d++) _f('2026-12-$d'): 3 * _mb,
      },
      now: _now,
      currentPath: _f('2026-12-18'),
    );
    expect(doomed, isEmpty);
  });

  test('files with foreign names are never touched', () {
    expect(
      AppLogger.selectLogsToDelete(
        sizes: {'notes.txt': 500 * _mb},
        now: _now,
      ),
      isEmpty,
    );
  });
}
