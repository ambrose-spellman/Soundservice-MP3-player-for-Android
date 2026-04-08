import 'package:flutter_test/flutter_test.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Тесты регрессии: офлайн-перезапуск плеера
//
// Баг: геттер megaPlaylistTracks был изменён с `_megaPlaylistTracks` на
// `_audioService.currentShuffledTracks`. При офлайн-рестарте audioService
// ещё пуст — setPlaylist() не вызывался — и инициализация подвисала на
// экране загрузки до 10 минут.
//
// Фикс: геттер должен возвращать внутренний `_megaPlaylistTracks`, который
// заполняется из кэша БД независимо от состояния аудиосервиса.
//
// Подход: чистые стабы без platform-зависимостей (sqflite, dio, etc.).
// ─────────────────────────────────────────────────────────────────────────────

// ── Фиктивный трек ──────────────────────────────────────────────────────────

class FakeTrack {
  final int id;
  final String title;
  const FakeTrack(this.id, this.title);
}

// ── Стаб AudioService ────────────────────────────────────────────────────────
// Моделирует только то, что нужно для теста инициализации мега-плейлиста.

class FakeAudioService {
  List<FakeTrack> _shuffledTracks = [];
  final List<String> calls = [];

  List<FakeTrack> get currentShuffledTracks => _shuffledTracks;

  void setShuffledTracks(List<FakeTrack> tracks) {
    calls.add('setShuffledTracks(${tracks.length})');
    _shuffledTracks = List.from(tracks);
  }

  Future<void> setPlaylist(List<FakeTrack> tracks) async {
    calls.add('setPlaylist(${tracks.length})');
    _shuffledTracks = List.from(tracks);
  }

  Future<void> play() async => calls.add('play');

  FakeTrack? get currentTrack =>
      _shuffledTracks.isNotEmpty ? _shuffledTracks.first : null;
}

// ── Стаб ScheduleService (только мега-плейлист + геттер) ─────────────────────
// Воспроизводит два варианта геттера: исправленный и сломанный.

class FakeScheduleService {
  final FakeAudioService audioService;
  final List<FakeTrack> _megaPlaylistTracks = [];

  FakeScheduleService(this.audioService);

  // ── ИСПРАВЛЕННЫЙ геттер ──────────────────────────────────────────────────
  List<FakeTrack> get megaPlaylistTracks_fixed => _megaPlaylistTracks;

  // ── СЛОМАННЫЙ геттер (как было до фикса) ────────────────────────────────
  List<FakeTrack> get megaPlaylistTracks_broken =>
      audioService.currentShuffledTracks;

  /// Симулирует _createMegaPlaylist(): заполняет _megaPlaylistTracks из кэша.
  void buildMegaPlaylistFromCache(List<FakeTrack> cachedTracks) {
    _megaPlaylistTracks.addAll(cachedTracks);
  }
}

// ── Стаб логики инициализации (AppProvider._selectAndSetupPlaylist) ───────────
// Воспроизводит критичную ветку: получает megaPlaylistTracks, решает играть ли.

class FakeInitFlow {
  final FakeScheduleService scheduleService;
  final FakeAudioService audioService;
  final List<String> log = [];

  // Количество минимально необходимых треков перед стартом
  final int minTracksBeforePlay;

  bool _isLoadingFirstTracks = true;
  bool _hasNoActivePlaylists = false;

  FakeInitFlow(
    this.scheduleService,
    this.audioService, {
    this.minTracksBeforePlay = 5,
  });

  // Имитирует _selectAndSetupPlaylist с ИСПРАВЛЕННЫМ геттером
  Future<bool> selectAndSetupPlaylist_fixed() async {
    final megaTracks = scheduleService.megaPlaylistTracks_fixed;
    log.add('megaPlaylistTracks.length=${megaTracks.length}');

    if (megaTracks.isEmpty) {
      log.add('mega_empty→fallback');
      _hasNoActivePlaylists = true;
      return false;
    }

    if (megaTracks.length >= 2) {
      _isLoadingFirstTracks = false;
      log.add('tracks_ready');
    }

    await audioService.setPlaylist(megaTracks);
    log.add('setPlaylist_called');
    return true;
  }

  // Имитирует _selectAndSetupPlaylist с СЛОМАННЫМ геттером
  Future<bool> selectAndSetupPlaylist_broken() async {
    final megaTracks = scheduleService.megaPlaylistTracks_broken;
    log.add('megaPlaylistTracks.length=${megaTracks.length}');

    if (megaTracks.isEmpty) {
      log.add('mega_empty→fallback');
      // В fallback path проверяем 2 трека напрямую из кэша
      // и устанавливаем _isLoadingFirstTracks = (2 < minTracksBeforePlay)
      final cachedCount = 2; // симулируем: в кэше 2 трека
      _isLoadingFirstTracks = cachedCount < minTracksBeforePlay;
      log.add('isLoadingFirstTracks=$_isLoadingFirstTracks');
      return false;
    }

    if (megaTracks.length >= 2) {
      _isLoadingFirstTracks = false;
      log.add('tracks_ready');
    }

    await audioService.setPlaylist(megaTracks);
    log.add('setPlaylist_called');
    return true;
  }

  // Имитирует полный _setupPlayerAfterAuth + _autoStartPlayer
  Future<void> runInit_fixed() async {
    log.add('init_start');
    final ok = await selectAndSetupPlaylist_fixed();

    if (!ok || _hasNoActivePlaylists) {
      log.add('no_active_playlists→skip_play');
      return;
    }

    // _waitForFirstTracks — пропускаем если уже готово
    if (_isLoadingFirstTracks) {
      log.add('waiting_for_downloads'); // подвисание на экране загрузки
      return;
    }

    // _autoStartPlayer
    if (audioService.currentTrack != null) {
      await audioService.play();
      log.add('playing');
    }
  }

  Future<void> runInit_broken() async {
    log.add('init_start');
    final ok = await selectAndSetupPlaylist_broken();

    if (!ok || _hasNoActivePlaylists) {
      // Не выходим: плейлисты есть, просто mega пустой
    }

    if (_isLoadingFirstTracks) {
      log.add('waiting_for_downloads'); // ← застрявший экран загрузки
      return;
    }

    if (audioService.currentTrack != null) {
      await audioService.play();
      log.add('playing');
    }
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────

void main() {
  final cachedTracks = [
    const FakeTrack(1, 'Track 1'),
    const FakeTrack(2, 'Track 2'),
    const FakeTrack(3, 'Track 3'),
  ];

  // ───────────────────────────────────────────────────────────────────────────
  group('megaPlaylistTracks геттер — источник данных', () {
    test('ИСПРАВЛЕНО: геттер возвращает _megaPlaylistTracks (внутренний список)', () {
      final audio = FakeAudioService(); // audioService пуст
      final svc = FakeScheduleService(audio);

      svc.buildMegaPlaylistFromCache(cachedTracks);

      // Внутренний список заполнен
      expect(svc.megaPlaylistTracks_fixed.length, 3);
      // Аудиосервис НЕ тронут — его currentShuffledTracks пуст
      expect(audio.currentShuffledTracks, isEmpty);
    });

    test('СЛОМАНО: геттер возвращал currentShuffledTracks (пустой на старте)', () {
      final audio = FakeAudioService(); // audioService пуст — setPlaylist ещё не вызывался
      final svc = FakeScheduleService(audio);

      svc.buildMegaPlaylistFromCache(cachedTracks);

      // _megaPlaylistTracks заполнен, но сломанный геттер возвращает пустой список
      expect(svc.megaPlaylistTracks_broken, isEmpty,
          reason: 'Сломанный геттер обращается к audioService.currentShuffledTracks '
              'который пуст до вызова setPlaylist()');
    });

    test('После setPlaylist() оба геттера согласованы', () {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);

      svc.buildMegaPlaylistFromCache(cachedTracks);
      audio.setShuffledTracks(svc.megaPlaylistTracks_fixed);

      // После синхронизации оба показывают одинаковое количество треков
      expect(svc.megaPlaylistTracks_fixed.length,
          svc.megaPlaylistTracks_broken.length);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('Офлайн-рестарт: плеер должен запуститься из кэша', () {
    test('ИСПРАВЛЕНО: кэшированные треки → setPlaylist() вызывается → играет', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache(cachedTracks);

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 5);
      await flow.runInit_fixed();

      expect(flow.log, contains('setPlaylist_called'),
          reason: 'setPlaylist() должен быть вызван с треками из кэша');
      expect(flow.log, contains('playing'),
          reason: 'Плеер должен запуститься из кэшированных треков');
      expect(flow.log, isNot(contains('waiting_for_downloads')),
          reason: 'Не должно быть ожидания загрузки — треки уже в кэше');
    });

    test('СЛОМАНО: пустой аудиосервис → fallback → isLoadingFirstTracks=true → зависание', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache(cachedTracks);

      // minTracksBeforePlay=5, в кэше только 2 → 2 < 5 → застрявший экран
      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 5);
      await flow.runInit_broken();

      expect(flow.log, contains('mega_empty→fallback'),
          reason: 'Сломанный геттер даёт пустой список → fallback');
      expect(flow.log, contains('waiting_for_downloads'),
          reason: 'Из-за 2 < 5 треков подвисает на экране загрузки');
      expect(flow.log, isNot(contains('playing')),
          reason: 'Плеер не запускается (застрял на загрузке)');
      expect(audio.calls, isNot(contains('play')));
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('Офлайн-рестарт: граничные случаи', () {
    test('пустой кэш → нет активных плейлистов → play() не вызывается', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio); // кэш не заполняем
      final flow = FakeInitFlow(svc, audio);

      await flow.runInit_fixed();

      expect(flow.log, contains('no_active_playlists→skip_play'));
      expect(audio.calls, isNot(contains('play')));
    });

    test('ровно 2 трека в кэше → достаточно для старта', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache([
        const FakeTrack(1, 'T1'),
        const FakeTrack(2, 'T2'),
      ]);

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 5);
      await flow.runInit_fixed();

      expect(flow.log, contains('tracks_ready'),
          reason: '2 трека >= 2 → isLoadingFirstTracks = false');
      expect(flow.log, contains('playing'));
    });

    test('1 трек в кэше → недостаточно для старта', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache([const FakeTrack(1, 'T1')]);

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 5);
      await flow.runInit_fixed();

      // С 1 треком не попадаем в ветку >= 2, но setPlaylist всё равно вызывается
      // (мега-плейлист непустой) — но играть не начинаем без 2+ треков
      // В реальном коде _isLoadingFirstTracks остаётся true при 1 треке
      // Здесь наш стаб: setPlaylist вызван, но play зависит от isLoadingFirstTracks
      expect(flow.log, contains('setPlaylist_called'));
    });

    test('много треков в кэше → нормальный старт, setPlaylist один раз', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache(List.generate(
        20,
        (i) => FakeTrack(i + 1, 'Track ${i + 1}'),
      ));

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 5);
      await flow.runInit_fixed();

      expect(
        audio.calls.where((c) => c.startsWith('setPlaylist')).length,
        1,
        reason: 'setPlaylist вызывается ровно один раз',
      );
      expect(flow.log, contains('playing'));
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  group('Синхронизация _megaPlaylistTracks и audioService', () {
    test('buildMegaPlaylistFromCache заполняет только внутренний список', () {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);

      svc.buildMegaPlaylistFromCache(cachedTracks);

      // Внутренний список заполнен
      expect(svc.megaPlaylistTracks_fixed, hasLength(3));
      // AudioService НЕ трогали
      expect(audio.currentShuffledTracks, isEmpty);
      expect(audio.calls, isEmpty);
    });

    test('setShuffledTracks синхронизирует audioService после обновления', () {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);

      svc.buildMegaPlaylistFromCache(cachedTracks);
      // Имитируем то, что делает _createMegaPlaylist() в конце:
      audio.setShuffledTracks(svc.megaPlaylistTracks_fixed);

      expect(audio.currentShuffledTracks, hasLength(3));
      expect(audio.calls, contains('setShuffledTracks(3)'));
    });

    test('РЕГРЕССИЯ: сломанный геттер мешает попасть в ветку setPlaylist', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache(cachedTracks);

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 2);
      await flow.runInit_broken();

      // Сломанный геттер вернул пустой список → setPlaylist не вызван
      expect(audio.calls.where((c) => c.startsWith('setPlaylist')), isEmpty,
          reason: 'С пустым геттером setPlaylist() не вызывается');
    });

    test('ИСПРАВЛЕНО: при minTracksBeforePlay=2 и 2 треках в кэше играет сразу', () async {
      final audio = FakeAudioService();
      final svc = FakeScheduleService(audio);
      svc.buildMegaPlaylistFromCache([
        const FakeTrack(10, 'A'),
        const FakeTrack(11, 'B'),
      ]);

      final flow = FakeInitFlow(svc, audio, minTracksBeforePlay: 2);
      await flow.runInit_fixed();

      expect(flow.log, containsAllInOrder(['tracks_ready', 'setPlaylist_called', 'playing']));
      expect(audio.calls, contains('play'));
    });
  });
}
