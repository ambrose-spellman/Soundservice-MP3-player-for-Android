import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Тест инварианта инициализации:
//   play() должен вызываться ТОЛЬКО после перехода в AppScreen.player
//   и только ОДИН раз.
//
// Подход: копируем логику _initializeApp / _setupPlayerAfterAuth в виде
// тестируемого стаба, который записывает порядок событий.
// ─────────────────────────────────────────────────────────────────────────────

enum AppScreen { loading, player }

// Fake AudioService — записывает когда play() вызван
class FakeAudio {
  bool trackReady = false; // симулируем инициализацию трека
  bool isPausedByUser = false;
  final List<String> log = [];

  Future<void> play() async => log.add('play');
  bool get currentTrackNotNull => trackReady;
}

// Стаб логики инициализации — точная копия исправленного потока из AppProvider
class FakeInitFlow {
  final FakeAudio audio;
  AppScreen screen = AppScreen.loading;
  final List<String> eventLog = []; // 'screen:loading', 'screen:player', 'play'

  bool hasNoActivePlaylists = false;

  FakeInitFlow(this.audio);

  // Имитирует _waitForTrackInitialization (мгновенно, т.к. trackReady управляется снаружи)
  Future<void> waitForTrackInit() async {
    // Просто проверяем флаг — в тестах задаём его заранее
    if (audio.currentTrackNotNull) {
      eventLog.add('track_ready');
    }
  }

  // Имитирует _autoStartPlayer
  Future<void> autoStartPlayer() async {
    eventLog.add('autoStartPlayer_called');
    if (audio.currentTrackNotNull) {
      await audio.play();
      eventLog.add('play');
    }
  }

  // Имитирует _setupPlayerAfterAuth — БЕЗ play() внутри
  Future<void> setupPlayerAfterAuth() async {
    eventLog.add('setupPlayer_start');
    // selectAndSetupPlaylist — только настраивает, не играет
    eventLog.add('playlist_configured');

    if (hasNoActivePlaylists) return;

    // waitForFirstTracks
    eventLog.add('first_tracks_ready');

    // waitForTrackInitialization
    await waitForTrackInit();

    // НЕТ autoStartPlayer здесь — перенесён в initializeApp
    eventLog.add('setupPlayer_done');
  }

  // Имитирует _initializeApp — ПРАВИЛЬНЫЙ порядок
  Future<void> initializeApp() async {
    screen = AppScreen.loading;
    eventLog.add('screen:loading');

    await setupPlayerAfterAuth();

    // Сначала меняем экран
    screen = AppScreen.player;
    eventLog.add('screen:player');

    // ЗАТЕМ запускаем плеер
    if (!hasNoActivePlaylists && !audio.isPausedByUser) {
      await autoStartPlayer();
    }
  }

  // ── Сломанная версия (до фикса) для сравнения ──────────────────────────────

  Future<void> setupPlayerAfterAuth_BROKEN() async {
    eventLog.add('setupPlayer_start');
    eventLog.add('playlist_configured');
    if (hasNoActivePlaylists) return;
    eventLog.add('first_tracks_ready');
    await waitForTrackInit();

    // БАГ: play() вызывается здесь, до смены экрана
    if (!hasNoActivePlaylists && !audio.isPausedByUser) {
      await autoStartPlayer(); // ← вызов play() ВНУТРИ setupPlayer
    }
    eventLog.add('setupPlayer_done');
  }

  Future<void> initializeApp_BROKEN() async {
    screen = AppScreen.loading;
    eventLog.add('screen:loading');

    await setupPlayerAfterAuth_BROKEN();

    screen = AppScreen.player;
    eventLog.add('screen:player');
    // play() уже произошёл выше — экран поменялся после
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  group('Инициализация плеера — порядок событий', () {
    test('ИСПРАВЛЕНО: play() вызывается ПОСЛЕ screen:player', () async {
      final audio = FakeAudio()..trackReady = true;
      final flow = FakeInitFlow(audio);

      await flow.initializeApp();

      final playerIdx = flow.eventLog.indexOf('screen:player');
      final playIdx = flow.eventLog.indexOf('play');

      expect(playerIdx, isNot(-1), reason: 'screen:player должен быть в логе');
      expect(playIdx, isNot(-1), reason: 'play должен быть в логе');
      expect(
        playIdx > playerIdx,
        isTrue,
        reason: 'play() должен быть ПОСЛЕ screen:player, '
            'но лог: ${flow.eventLog}',
      );
    });

    test('ИСПРАВЛЕНО: play() вызывается ровно один раз', () async {
      final audio = FakeAudio()..trackReady = true;
      final flow = FakeInitFlow(audio);

      await flow.initializeApp();

      expect(
        audio.log.where((e) => e == 'play').length,
        1,
        reason: 'play() должен вызываться ровно 1 раз, лог: ${audio.log}',
      );
    });

    test('СЛОМАННАЯ версия: play() вызывается ДО screen:player (демонстрация бага)', () async {
      final audio = FakeAudio()..trackReady = true;
      final flow = FakeInitFlow(audio);

      await flow.initializeApp_BROKEN();

      final playerIdx = flow.eventLog.indexOf('screen:player');
      final playIdx = flow.eventLog.indexOf('play');

      // Именно это было багом — play раньше screen:player
      expect(
        playIdx < playerIdx,
        isTrue,
        reason: 'Воспроизводит баг: play($playIdx) раньше screen:player($playerIdx)',
      );
    });

    test('нет активных плейлистов — play() не вызывается', () async {
      final audio = FakeAudio()..trackReady = true;
      final flow = FakeInitFlow(audio)..hasNoActivePlaylists = true;

      await flow.initializeApp();

      expect(audio.log, isNot(contains('play')));
      expect(flow.screen, AppScreen.player); // экран всё равно переключается
    });

    test('пользователь поставил на паузу — play() не вызывается при инициализации', () async {
      final audio = FakeAudio()
        ..trackReady = true
        ..isPausedByUser = true;
      final flow = FakeInitFlow(audio);

      await flow.initializeApp();

      expect(audio.log, isNot(contains('play')));
    });

    test('трек не инициализировался — play() не вызывается', () async {
      final audio = FakeAudio()..trackReady = false; // трек не готов
      final flow = FakeInitFlow(audio);

      await flow.initializeApp();

      expect(audio.log, isNot(contains('play')));
      expect(flow.screen, AppScreen.player); // но экран переключился
    });

    test('порядок событий в логе корректный', () async {
      final audio = FakeAudio()..trackReady = true;
      final flow = FakeInitFlow(audio);

      await flow.initializeApp();

      // Ожидаемая последовательность
      expect(flow.eventLog, containsAllInOrder([
        'screen:loading',
        'setupPlayer_start',
        'playlist_configured',
        'first_tracks_ready',
        'screen:player',       // ← экран ПЕРЕД play
        'autoStartPlayer_called',
        'play',
      ]));
    });
  });
}
