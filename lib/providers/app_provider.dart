import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/schedule_service.dart';
import '../models/playlist.dart';
import 'package:connectivity_plus/connectivity_plus.dart';

class AppProvider extends ChangeNotifier {
  final ScheduleService _scheduleService = ScheduleService();
  List<Playlist> _playlists = [];
  Playlist? _currentPlaylist;
  bool _isAuthenticated = false;
  String? _authCode;
  bool _isLoading = false;
  String? _errorMessage;

  AppProvider() {
    // Подписываемся на изменения в ScheduleService
    _scheduleService.addListener(_onScheduleServiceChanged);
  }

  void _onScheduleServiceChanged() {
    // Обновляем плейлисты при изменении в ScheduleService
    _playlists = _scheduleService.playlists;
    notifyListeners();
  }

  // Геттеры
  bool get isLoading => _isLoading;
  bool get isAuthenticated => _isAuthenticated;
  String? get authCode => _authCode;
  String? get errorMessage => _errorMessage;
  List<Playlist> get playlists => _playlists;
  Playlist? get currentPlaylist => _currentPlaylist;
  ScheduleService get scheduleService => _scheduleService;
  // Прогресс скачивания треков активного плейлиста
  int? get downloadTotal => _scheduleService.downloadTotal;
  int? get downloadCurrent => _scheduleService.downloadCurrent;
  bool get isDownloading => _scheduleService.isDownloading;

  // Инициализация приложения
  Future<void> initialize() async {
    _setLoading(true);
    try {
      await _scheduleService.syncNtpTime(); // Синхронизация времени через NTP
      final prefs = await SharedPreferences.getInstance();
      final savedCode = prefs.getString('auth_code');
      if (savedCode != null) {
        // Проверяем интернет
        final connectivity = await Connectivity().checkConnectivity();
        if (connectivity == ConnectivityResult.none) {
          // Оффлайн: пробуем загрузить из кэша
          await _scheduleService.loadFromCache();
          _playlists = _scheduleService.playlists;
          Playlist? active = getActivePlaylistForTime(DateTime.now());
          if (active != null) {
            _currentPlaylist = active;
            _isAuthenticated = true;
            // Инициализируем аудиосервис с активным плейлистом
            await _scheduleService.audioService.setPlaylist(active);
          } else if (_playlists.isNotEmpty) {
            _currentPlaylist = _playlists.first;
            _isAuthenticated = true;
            // Инициализируем аудиосервис с первым плейлистом
            await _scheduleService.audioService.setPlaylist(_playlists.first);
          } else {
            _currentPlaylist = null;
            _isAuthenticated = false;
          }
        } else {
          // Онлайн: обычная авторизация
          await authenticate(savedCode);
        }
      }
    } catch (e) {
      _setError('Ошибка инициализации: $e');
    } finally {
      _setLoading(false);
    }
  }

  // Авторизация по коду
  Future<bool> authenticate(String code) async {
    _setLoading(true);
    _clearError();

    try {
      final success = await _scheduleService.initialize(code);

      if (success) {
        _authCode = code;
        _isAuthenticated = true;
        _playlists = _scheduleService.playlists;

        // Сначала пытаемся найти активный плейлист по расписанию
        Playlist? active = getActivePlaylistForTime(DateTime.now());
        if (active != null) {
          _currentPlaylist = active;
          debugPrint(
            '[AppProvider] Set active playlist by schedule: ${active.name}',
          );
        } else if (_playlists.isNotEmpty) {
          // Если нет активного по расписанию, берем первый плейлист
          _currentPlaylist = _playlists.first;
          debugPrint(
            '[AppProvider] Set first playlist as current: ${_playlists.first.name}',
          );
        } else {
          _currentPlaylist = null;
          debugPrint('[AppProvider] No playlists available');
        }

        // Сохраняем код
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('auth_code', code);

        notifyListeners();
        return true;
      } else {
        _setError('Не удалось загрузить плейлисты, проверьте подключение');
        return false;
      }
    } catch (e) {
      // Проверяем, является ли ошибка связанной с неверным кодом
      debugPrint('[AppProvider] Ошибка авторизации: $e');
      debugPrint('[AppProvider] Тип ошибки: ${e.runtimeType}');

      if (e.toString().contains('Неверный код') ||
          e.toString().contains('404') ||
          e.toString().contains('401') ||
          e.toString().contains('код доступа')) {
        _setError('Код безопасности неверный');
      } else {
        _setError('Ошибка авторизации: $e');
      }
      return false;
    } finally {
      _setLoading(false);
    }
  }

  // Выход из аккаунта
  Future<void> logout() async {
    _setLoading(true);

    try {
      // Сначала останавливаем все процессы в ScheduleService
      _scheduleService.logout();

      // Затем очищаем состояние AppProvider
      _isAuthenticated = false;
      _authCode = null;
      _playlists = [];
      _currentPlaylist = null;

      // Удаляем сохраненный код
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove('auth_code');

      notifyListeners();
    } catch (e) {
      _setError('Ошибка выхода: $e');
    } finally {
      _setLoading(false);
    }
  }

  // Обновление плейлистов
  Future<void> refreshPlaylists() async {
    if (!_isAuthenticated) return;

    try {
      await _scheduleService.forceSync();
      _playlists = _scheduleService.playlists;

      // Всегда обновляем активный плейлист по расписанию после обновления
      final activeBySchedule = getActivePlaylistForTime(DateTime.now());
      if (activeBySchedule != null) {
        _currentPlaylist = activeBySchedule;
        debugPrint(
          '[AppProvider] Updated active playlist by schedule: ${activeBySchedule.name}',
        );
      } else if (_playlists.isNotEmpty) {
        // Если нет активного по расписанию, берем первый плейлист
        _currentPlaylist = _playlists.first;
        debugPrint(
          '[AppProvider] Set first playlist as current: ${_playlists.first.name}',
        );
      } else {
        _currentPlaylist = null;
        debugPrint('[AppProvider] No playlists available');
      }

      notifyListeners();
    } catch (e) {
      _setError('Ошибка обновления: $e');
    }
  }

  // Обновление текущего плейлиста
  void updateCurrentPlaylist({Playlist? force}) {
    debugPrint(
      '[AppProvider] updateCurrentPlaylist called with force: ${force?.name}',
    );

    if (force != null) {
      _currentPlaylist = force;
      debugPrint('[AppProvider] Force set current playlist: ${force.name}');
    } else {
      // Сначала пытаемся найти активный плейлист по расписанию
      Playlist? active = getActivePlaylistForTime(DateTime.now());
      if (active != null) {
        _currentPlaylist = active;
        debugPrint(
          '[AppProvider] Set active playlist by schedule: ${active.name}',
        );
      } else if (_playlists.isNotEmpty) {
        // Если нет активного по расписанию, берем первый плейлист
        _currentPlaylist = _playlists.first;
        debugPrint(
          '[AppProvider] Set first playlist as current: ${_playlists.first.name}',
        );
      } else {
        _currentPlaylist = null;
        debugPrint('[AppProvider] No playlists available');
      }
    }
    debugPrint(
      '[AppProvider] Final current playlist: ${_currentPlaylist?.name}',
    );
    notifyListeners();
  }

  // Получение активного плейлиста для времени
  Playlist? getActivePlaylistForTime(DateTime time) {
    return _scheduleService.getActivePlaylistForTime(time);
  }

  // Получение следующего плейлиста
  Playlist? getNextPlaylist() {
    return _scheduleService.getNextPlaylist();
  }

  // Проверка валидности кода
  bool isValidCode(String code) {
    return code.length == 6 && RegExp(r'^[A-Z0-9]{6}$').hasMatch(code);
  }

  // Проверяет, что все треки плейлиста скачаны и их файлы существуют на диске
  Future<bool> isPlaylistFullyDownloaded(Playlist playlist) {
    return _scheduleService.isPlaylistFullyDownloaded(playlist);
  }

  // Возвращает только полностью скачанные плейлисты
  Future<List<Playlist>> getFullyDownloadedPlaylists() {
    return _scheduleService.getFullyDownloadedPlaylists();
  }

  // Публичный метод для управления состоянием загрузки
  void setLoading(bool loading) {
    _isLoading = loading;
    notifyListeners();
  }

  // Приватные методы
  void _setLoading(bool loading) {
    _isLoading = loading;
    notifyListeners();
  }

  void _setError(String error) {
    _errorMessage = error;
    notifyListeners();
  }

  void _clearError() {
    _errorMessage = null;
    notifyListeners();
  }

  // Добавить публичный метод для реакции на полную загрузку плейлиста
  void onPlaylistFullyDownloaded() {
    updateCurrentPlaylist();
    notifyListeners();
  }

  @override
  void dispose() {
    _scheduleService.removeListener(_onScheduleServiceChanged);
    _scheduleService.dispose();
    super.dispose();
  }
}
