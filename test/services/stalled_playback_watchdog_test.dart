// Фиксирует баг 19.12/20.12 (1.4.29–1.4.36): в 09:40 расписание включилось,
// два автостарта (ScheduleService + AppProvider) сработали одновременно,
// forceReinit деинитил движок под play(), и плеер молчал час
// (HB: playing=false track=63401 userPause=false active=4) до ручного перезапуска.
// Сторож должен распознавать это состояние — и только его.
import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/services/schedule_service.dart';

bool _stalled({
  bool playing = false,
  bool hasCurrentTrack = true,
  bool pausedByUser = false,
  bool playingCommercial = false,
  bool navigating = false,
  int activePlaylists = 4,
}) =>
    ScheduleService.isPlaybackStalled(
      playing: playing,
      hasCurrentTrack: hasCurrentTrack,
      pausedByUser: pausedByUser,
      playingCommercial: playingCommercial,
      navigating: navigating,
      activePlaylists: activePlaylists,
    );

void main() {
  test('состояние из лога 20.12 09:41 — зависание', () {
    expect(_stalled(), isTrue);
  });

  test('играет — не зависание', () {
    expect(_stalled(playing: true), isFalse);
  });

  test('пауза пользователя — не зависание', () {
    expect(_stalled(pausedByUser: true), isFalse);
  });

  test('ночь: нет активных плейлистов — не зависание', () {
    expect(_stalled(activePlaylists: 0, hasCurrentTrack: false), isFalse);
    expect(_stalled(activePlaylists: 0), isFalse);
  });

  test('трек не выбран (ещё качается/старт) — не зависание', () {
    expect(_stalled(hasCurrentTrack: false), isFalse);
  });

  test('реклама или навигация — не зависание', () {
    expect(_stalled(playingCommercial: true), isFalse);
    expect(_stalled(navigating: true), isFalse);
  });
}
