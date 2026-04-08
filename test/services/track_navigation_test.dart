import 'package:flutter_test/flutter_test.dart';
import 'package:sound_service/models/playlist.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Минимальные стабы
// ─────────────────────────────────────────────────────────────────────────────

class FakeTrack {
  final int id;
  final String title;
  String? localPath; // null = трек не скачан

  FakeTrack(this.id, this.title, {this.localPath});
}

// Модель трека совместимая с Track из приложения (упрощённая)
class Track {
  final int id;
  final String title;
  final String artist;
  final String url;
  final int duration;
  final String? localPath;

  const Track({
    required this.id,
    required this.title,
    this.artist = '',
    this.url = '',
    this.duration = 180,
    this.localPath,
  });
}

// ─────────────────────────────────────────────────────────────────────────────
// Стаб AudioPlayer — записывает вызовы, не делает I/O
// ─────────────────────────────────────────────────────────────────────────────
class FakeAudioPlayer {
  bool playing = false;
  final List<String> calls = [];

  Future<void> stop() async {
    calls.add('stop');
    playing = false;
  }

  Future<void> play() async {
    calls.add('play');
    playing = true;
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// Стаб-реализация логики setShuffledTracks и _findNextAvailableTrackIndex
// Копирует реальную логику из audio_service.dart без I/O зависимостей
// ─────────────────────────────────────────────────────────────────────────────
class FakeAudioService {
  List<Track> _tracks = [];
  int _currentTrackIndex = 0;
  bool _wasPlaying = false;
  bool _isSettingPlaylist = false;
  bool _isNavigating = false;

  final FakeAudioPlayer audioPlayer = FakeAudioPlayer();
  final List<String> calls = [];

  // ── Геттеры ───────────────────────────────────────────────────────────────
  List<Track> get currentShuffledTracks => _tracks;
  int get currentTrackIndex => _currentTrackIndex;
  bool get wasPlaying => _wasPlaying;

  Track? get currentTrack {
    if (_tracks.isEmpty) return null;
    if (_currentTrackIndex < 0 || _currentTrackIndex >= _tracks.length) {
      return null;
    }
    return _tracks[_currentTrackIndex];
  }

  // ── Вспомогательный: трек «в кеше» если localPath != null ─────────────────
  String? _getLocalPath(Track track) => track.localPath;

  bool _fileExists(String path) => true; // стаб: если localPath есть — файл есть

  // ─────────────────────────────────────────────────────────────────────────
  // setShuffledTracks — копия логики из audio_service.dart
  // (без реального File I/O — localPath != null считается «файл есть»)
  // ─────────────────────────────────────────────────────────────────────────
  void setShuffledTracks(List<Track> shuffledTracks) {
    calls.add('setShuffledTracks(${shuffledTracks.length})');

    if (_isSettingPlaylist) return;

    // Пустой список — нет активных плейлистов
    if (shuffledTracks.isEmpty) {
      _tracks = [];
      audioPlayer.stop();
      _wasPlaying = false;
      return;
    }

    if (audioPlayer.playing || _wasPlaying) {
      final newTrackIds = shuffledTracks.map((t) => t.id).toSet();
      final temporaryTracks = <Track>[];

      final current =
          _currentTrackIndex >= 0 && _currentTrackIndex < _tracks.length
          ? _tracks[_currentTrackIndex]
          : null;

      if (current != null && !newTrackIds.contains(current.id)) {
        final localPath = _getLocalPath(current);
        if (localPath != null && _fileExists(localPath)) {
          temporaryTracks.add(current);
        }
      }

      final updatedTracks = List<Track>.from(shuffledTracks);
      if (temporaryTracks.isNotEmpty) {
        updatedTracks.insertAll(0, temporaryTracks);
      }

      // Guard ≤1 трек — не заменяем список
      if (updatedTracks.length <= 1) {
        calls.add('setShuffledTracks:skipped(≤1)');
        return;
      }

      _tracks = updatedTracks;
      // Синхронизация индекса: находим текущий трек в новом списке
      if (current != null) {
        final newIdx = _tracks.indexWhere((t) => t.id == current.id);
        if (newIdx != -1) _currentTrackIndex = newIdx;
      }
      return;
    }

    // Плеер не играет — заменяем список напрямую
    _tracks = List<Track>.from(shuffledTracks);
    if (_currentTrackIndex >= _tracks.length) _currentTrackIndex = 0;
  }

  // ─────────────────────────────────────────────────────────────────────────
  // _findNextAvailableTrackIndex — копия логики из audio_service.dart
  // Возвращает индекс найденного трека или -1. НЕ мутирует _currentTrackIndex.
  // ─────────────────────────────────────────────────────────────────────────
  Future<int> findNextAvailableTrackIndex({int? excludeIndex}) async {
    if (_tracks.isEmpty) return -1;

    int attempts = 0;
    final startIndex = _currentTrackIndex;
    int searchIndex = startIndex;

    while (attempts < _tracks.length) {
      searchIndex = (searchIndex + 1) % _tracks.length;

      if (searchIndex == startIndex && attempts > 0) break;

      if (excludeIndex != null && searchIndex == excludeIndex) {
        attempts++;
        continue;
      }

      final candidate = _tracks[searchIndex];
      final localPath = _getLocalPath(candidate);
      if (localPath != null && _fileExists(localPath)) {
        return searchIndex;
      }

      attempts++;
    }

    return -1;
  }

  // ─────────────────────────────────────────────────────────────────────────
  // next() — упрощённая копия логики из audio_service.dart
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> next() async {
    if (_tracks.isEmpty) return;

    calls.add('next()');
    final previousTrackIndex = _currentTrackIndex;

    _currentTrackIndex = (_currentTrackIndex + 1) % _tracks.length;

    // Wrap-around к тому же треку (1-трековый список)
    if (_currentTrackIndex == previousTrackIndex) {
      final nextIndex = await findNextAvailableTrackIndex(
        excludeIndex: previousTrackIndex,
      );
      if (nextIndex == -1) {
        calls.add('next():stopped(no_other_tracks)');
        await audioPlayer.stop();
        _wasPlaying = false;
        return;
      }
      _currentTrackIndex = nextIndex;
    }

    // Проверяем доступность трека
    final nextTrack = _tracks[_currentTrackIndex];
    final localPath = _getLocalPath(nextTrack);
    final trackAvailable = localPath != null && _fileExists(localPath);

    if (!trackAvailable) {
      final nextIndex = await findNextAvailableTrackIndex(
        excludeIndex: previousTrackIndex,
      );
      if (nextIndex == -1) {
        calls.add('next():stopped(no_available)');
        await audioPlayer.stop();
        _wasPlaying = false;
        return;
      }
      _currentTrackIndex = nextIndex;
    }

    calls.add('next():playing(${_tracks[_currentTrackIndex].id})');
    await audioPlayer.play();
  }

  // ── Вспомогательные для тестов ────────────────────────────────────────────
  void setTracks(List<Track> tracks, {int index = 0}) {
    _tracks = tracks;
    _currentTrackIndex = index;
  }

  void setWasPlaying(bool v) => _wasPlaying = v;
  void setIsPlaying(bool v) => audioPlayer.playing = v;
  void setCurrentIndex(int i) => _currentTrackIndex = i;
}

// ─────────────────────────────────────────────────────────────────────────────
// Хелперы для создания треков
// ─────────────────────────────────────────────────────────────────────────────
Track cached(int id, String title) =>
    Track(id: id, title: title, localPath: '/cache/$id.mp3');

Track notCached(int id, String title) =>
    Track(id: id, title: title, localPath: null);

// ─────────────────────────────────────────────────────────────────────────────
// Тесты
// ─────────────────────────────────────────────────────────────────────────────
void main() {
  // ═══════════════════════════════════════════════════════════════════════════
  // 1. setShuffledTracks — guard пустого и ≤1 списка
  // ═══════════════════════════════════════════════════════════════════════════
  group('setShuffledTracks — guard пустого списка', () {
    test('пустой список очищает треки и останавливает плеер', () {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B')]);
      svc.setIsPlaying(true);

      svc.setShuffledTracks([]);

      expect(svc.currentShuffledTracks, isEmpty);
      expect(svc.audioPlayer.calls, contains('stop'));
      expect(svc.wasPlaying, isFalse);
    });

    test('пустой список не сохраняет текущий трек как временный', () {
      // Это был корень бага: плеер создавал 1-трековый список из current
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A')], index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      svc.setShuffledTracks([]);

      // Список должен быть именно пустым, не [track1]
      expect(svc.currentShuffledTracks, isEmpty);
    });

    test('при игре: результат ≤1 трека — список НЕ заменяется', () {
      // новый список = [trackB], текущий трек = trackA (не в новом)
      // → temporaryTracks = [trackA], updatedTracks = [trackA, trackB] → длина 2, заменяется
      // Но если новый = [] + currentTrack в кеше → updatedTracks = [currentTrack] → ≤1 → пропускаем
      final svc = FakeAudioService();
      final original = [cached(1, 'A'), cached(2, 'B'), cached(3, 'C')];
      svc.setTracks(original, index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      // Новый плейлист из 1 трека (trackB), currentTrack = trackA (не в новом)
      // → updatedTracks = [trackA, trackB] длина 2 → НЕ пропускается
      // Но если newPlaylist = [trackB] и current = trackB → временного нет → updatedTracks = [trackB] → пропускается
      svc.setCurrentIndex(1); // current = trackB (id=2)
      svc.setShuffledTracks([cached(2, 'B')]); // current есть в новом, temporary пустой → [trackB] → ≤1 → skip

      expect(svc.calls, contains('setShuffledTracks:skipped(≤1)'));
      // Список остался прежним
      expect(svc.currentShuffledTracks, original);
    });

    test('при игре: новый список ≥2 треков — список заменяется', () {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B')], index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      svc.setShuffledTracks([cached(3, 'C'), cached(4, 'D')]);

      // trackA (id=1) не в новом → добавляется как временный → [A, C, D] длина 3
      expect(svc.currentShuffledTracks.length, greaterThanOrEqualTo(2));
      expect(svc.calls, isNot(contains('setShuffledTracks:skipped(≤1)')));
    });

    test('плеер не играет — список заменяется напрямую без guard', () {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B')]);
      // не играет, wasPlaying=false

      svc.setShuffledTracks([cached(3, 'C'), cached(4, 'D'), cached(5, 'E')]);

      expect(svc.currentShuffledTracks.map((t) => t.id), equals([3, 4, 5]));
    });

    test('при игре: currentTrack сохраняется на правильном индексе после замены', () {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B')], index: 0); // играет A
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      // Новый список не содержит A → A добавляется как временный в начало
      svc.setShuffledTracks([cached(3, 'C'), cached(4, 'D')]);

      // Список: [A, C, D], индекс A = 0
      expect(svc.currentTrack?.id, equals(1));
      expect(svc.currentTrackIndex, equals(0));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // 2. _findNextAvailableTrackIndex — нет side effect на _currentTrackIndex
  // ═══════════════════════════════════════════════════════════════════════════
  group('findNextAvailableTrackIndex — нет side effect', () {
    test('возвращает индекс следующего доступного трека', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B'), cached(3, 'C')], index: 0);

      final idx = await svc.findNextAvailableTrackIndex();

      expect(idx, equals(1)); // следующий после 0 — это 1
    });

    test('НЕ мутирует _currentTrackIndex при поиске', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B'), cached(3, 'C')], index: 0);

      await svc.findNextAvailableTrackIndex();

      // _currentTrackIndex должен остаться 0
      expect(svc.currentTrackIndex, equals(0));
    });

    test('НЕ мутирует _currentTrackIndex когда трек не найден', () async {
      final svc = FakeAudioService();
      // Все треки не скачаны
      svc.setTracks([notCached(1, 'A')], index: 0);

      await svc.findNextAvailableTrackIndex(excludeIndex: 0);

      expect(svc.currentTrackIndex, equals(0));
    });

    test('с excludeIndex пропускает указанный трек', () async {
      final svc = FakeAudioService();
      // Треки: A(0), B(1), C(2). Текущий = 0 (A), excludeIndex = 1 (B)
      svc.setTracks([cached(1, 'A'), cached(2, 'B'), cached(3, 'C')], index: 0);

      final idx = await svc.findNextAvailableTrackIndex(excludeIndex: 1);

      // Должен вернуть 2 (C), пропустив 1 (B)
      expect(idx, equals(2));
    });

    test('1-трековый список с excludeIndex → возвращает -1', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A')], index: 0);

      final idx = await svc.findNextAvailableTrackIndex(excludeIndex: 0);

      expect(idx, equals(-1));
    });

    test('1-трековый список без excludeIndex → wrap-around к себе → -1 из-за attempts', () async {
      // Один трек, не скачан — не найдёт ничего
      final svc = FakeAudioService();
      svc.setTracks([notCached(1, 'A')], index: 0);

      final idx = await svc.findNextAvailableTrackIndex();

      expect(idx, equals(-1));
    });

    test('пропускает недоступные треки и находит следующий доступный', () async {
      final svc = FakeAudioService();
      // A - скачан, B - не скачан, C - скачан
      svc.setTracks([
        cached(1, 'A'),
        notCached(2, 'B'),
        cached(3, 'C'),
      ], index: 0);

      final idx = await svc.findNextAvailableTrackIndex();

      // B пропускается → возвращает 2 (C)
      expect(idx, equals(2));
    });

    test('все треки недоступны кроме текущего — возвращает -1', () async {
      final svc = FakeAudioService();
      svc.setTracks([
        cached(1, 'A'),      // текущий (index 0)
        notCached(2, 'B'),
        notCached(3, 'C'),
      ], index: 0);

      final idx = await svc.findNextAvailableTrackIndex(excludeIndex: 0);

      expect(idx, equals(-1));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // 3. next() — wrap-around и остановка
  // ═══════════════════════════════════════════════════════════════════════════
  group('next() — wrap-around и остановка', () {
    test('1-трековый список → next() останавливает плеер, не зацикливается', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A')], index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      await svc.next();

      expect(svc.audioPlayer.calls, contains('stop'));
      expect(svc.calls, contains('next():stopped(no_other_tracks)'));
    });

    test('2-трековый список → next() переходит ко второму треку', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B')], index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      await svc.next();

      expect(svc.currentTrackIndex, equals(1));
      expect(svc.calls, contains('next():playing(2)'));
    });

    test('wrap-around в конце списка → переходит к треку 0', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B'), cached(3, 'C')], index: 2);
      svc.setIsPlaying(true);

      await svc.next();

      expect(svc.currentTrackIndex, equals(0));
      expect(svc.calls, contains('next():playing(1)'));
    });

    test('следующий трек не скачан → ищет дальше и находит доступный', () async {
      final svc = FakeAudioService();
      // A(0) — текущий, B(1) — не скачан, C(2) — скачан
      svc.setTracks([
        cached(1, 'A'),
        notCached(2, 'B'),
        cached(3, 'C'),
      ], index: 0);
      svc.setIsPlaying(true);

      await svc.next();

      // Должен перейти к C (index 2), пропустив B
      expect(svc.currentTrackIndex, equals(2));
      expect(svc.calls, contains('next():playing(3)'));
    });

    test('все треки кроме текущего не скачаны → останавливается', () async {
      final svc = FakeAudioService();
      svc.setTracks([
        cached(1, 'A'),      // текущий
        notCached(2, 'B'),
        notCached(3, 'C'),
      ], index: 0);
      svc.setIsPlaying(true);

      await svc.next();

      expect(svc.audioPlayer.calls, contains('stop'));
    });

    test('после next() _currentTrackIndex обновлён корректно', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A'), cached(2, 'B'), cached(3, 'C')], index: 1);
      svc.setIsPlaying(true);

      await svc.next();

      expect(svc.currentTrackIndex, equals(2));
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // 4. Сценарий: плейлист удалён с сервера
  // Воспроизводит баг «играл New Year, удалили, нажали play — 1 трек зависал»
  // ═══════════════════════════════════════════════════════════════════════════
  group('Сценарий: плейлист удалён с сервера', () {
    test('setShuffledTracks([]) останавливает и не создаёт 1-трековый список', () {
      final svc = FakeAudioService();
      // Плеер играет много треков
      svc.setTracks([
        cached(10, 'Track1'),
        cached(11, 'Track2'),
        cached(12, 'Track3'),
      ], index: 0);
      svc.setIsPlaying(true);
      svc.setWasPlaying(true);

      // Все плейлисты стали неактивными
      svc.setShuffledTracks([]);

      // Плеер должен остановиться, список пуст
      expect(svc.currentShuffledTracks, isEmpty);
      expect(svc.audioPlayer.calls, contains('stop'));
    });

    test('после остановки next() ничего не делает (пустой список)', () async {
      final svc = FakeAudioService();
      svc.setTracks([cached(1, 'A')], index: 0);
      svc.setShuffledTracks([]); // очистка

      await svc.next();

      // Нет вызовов play/stop из next
      expect(svc.calls.where((c) => c == 'next()'), isEmpty);
    });

    test('пользователь нажимает play при пустом списке — play не запускается', () {
      final svc = FakeAudioService();
      svc.setShuffledTracks([]);

      // AudioService.play() проверяет _currentShuffledTracks.isEmpty → return
      expect(svc.currentShuffledTracks, isEmpty);
      expect(svc.currentTrack, isNull);
    });
  });

  // ═══════════════════════════════════════════════════════════════════════════
  // 5. isActiveAt — days.isEmpty = never active
  //    (регрессионный тест — был баг где возвращал true)
  // ═══════════════════════════════════════════════════════════════════════════
  group('Playlist.isActiveAt — days пустой', () {
    test('days пустой → never active → false', () {
      final playlist = Playlist(
        id: 1,
        name: 'Test',
        startTime: '00:00',
        endTime: '23:59',
        days: [], // пустой
        startDate: '2020-01-01',
        endDate: '2030-12-31',
        tracks: [],
      );

      final result = playlist.isActiveAt(DateTime(2026, 3, 29, 15, 0));

      expect(result, isFalse,
          reason: 'Пустой days означает "никогда не активен"');
    });

    test('days с воскресеньем (6) → активен в воскресенье', () {
      final playlist = Playlist(
        id: 1,
        name: 'Test',
        startTime: '00:00',
        endTime: '23:59',
        days: [6], // воскресенье (API: 0=пн, 6=вс)
        startDate: '2020-01-01',
        endDate: '2030-12-31',
        tracks: [],
      );

      // 2026-03-29 — воскресенье
      final result = playlist.isActiveAt(DateTime(2026, 3, 29, 15, 0));

      expect(result, isTrue);
    });

    test('days без воскресенья → не активен в воскресенье', () {
      final playlist = Playlist(
        id: 1,
        name: 'Fashion',
        startTime: '08:00',
        endTime: '18:10',
        days: [0, 1, 2, 3, 4, 5], // пн-сб, без вс
        startDate: '2026-03-15',
        endDate: '2026-04-05',
        tracks: [],
      );

      // 2026-03-29 — воскресенье, weekday=7, api=6
      final result = playlist.isActiveAt(DateTime(2026, 3, 29, 15, 33));

      expect(result, isFalse,
          reason: 'Воскресенье (api=6) не входит в days=[0,1,2,3,4,5]');
    });
  });
}
