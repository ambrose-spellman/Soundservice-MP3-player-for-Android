import 'dart:async';
import 'package:just_audio/just_audio.dart' show ProcessingState;
import '../../models/playlist.dart';
import '../cache_service.dart' hide debugPrint;
import '../api_service.dart';
import 'controllers/soloud_crossfade_controller.dart';

/// Shared mutable state for AudioPlayerService and its controllers.
///
/// All controllers receive a reference to this object and read/write
/// shared state through it, avoiding circular dependencies.
class AudioServiceState {
  final SoLoudCrossfadeController audioPlayer;

  // ── Playlist & Track ──
  Playlist? currentPlaylist;
  List<Playlist> currentActivePlaylists = [];
  List<Track> currentShuffledTracks = [];
  int currentTrackIndex = 0;
  final Map<int, String> localPathsCache = {};
  final Map<int, Track> historyTrackSnapshots = {};

  // ── History ──
  final List<int> playedTracksHistory = [];
  static const int historySnapshotLimit = 300;
  int? historyPosition;

  // ── Playback ──
  bool wasPlaying = false;
  bool isPausedByUser = false;
  bool isSettingPlaylist = false;

  // ── Navigation guards ──
  bool isNavigating = false;
  bool isRefiltering = false;
  bool isAddingToBlacklist = false;
  // Watchdog: автоматически сбрасывает isNavigating если он завис > 15с
  Timer? navigationWatchdogTimer;

  // ── Blacklist rate limit ──
  // Метки времени успешных банов за последний час (anti-abuse: не больше
  // N в час, вместо старого порога "минимум 15 треков должно остаться").
  // В памяти, не персистится — рестарт приложения сбрасывает окно, это
  // осознанный компромисс (защита от случайного/импульсивного
  // "выбанил весь плейлист", а не hardened rate-limit).
  final List<DateTime> recentBlacklistTimestamps = [];

  // ── Volume ──
  double normalVolume = 1.0;
  double? savedMusicVolume;
  // Буст громкости рекламы над громкостью музыки в НАСТОЯЩИХ dB —
  // применяется как мультипликативный коэффициент 10^(dB/20), не
  // аддитивная прибавка. Настраивается пользователем в Настройках, 4
  // значения (см. AppProvider.adVolumeBoostDb/adVolumeBoostLevel).
  double commercialVolumeBoostDb = 0.0;

  // ── Fade flags (written by VolumeFadeController, read by others) ──
  bool isFadingOut = false;
  bool isFadingIn = false;

  // ── Commercial ──
  bool isPlayingCommercial = false;
  bool isResumingAfterCommercial = false;
  DateTime? resumeStartTime;

  // ── Track completion detection ──
  bool isCheckingCompletion = false;
  Duration? lastPositionSnapshot;
  DateTime? lastPositionSnapshotTime;
  Timer? completionGuardTimer;

  // ── Seeking ──
  bool isSeeking = false;
  DateTime? lastSeekTime;
  Timer? seekCompleteTimer;

  // ── Processing state tracking ──
  ProcessingState? lastProcessingState;
  DateTime? lastLoadingTransitionTime;
  ProcessingState? lastLoggedProcessingState;
  bool? lastLoggedPlayingState;
  StreamSubscription<bool>? playingStateSubscription;
  /// Последний отправленный на сервер статус канала ('active' | 'inactive').
  /// Де-дуп для PATCH /schedule/channel: шлём только когда статус реально
  /// поменялся, иначе playerStateStream тикал бы спам.
  String? lastSentChannelStatus;
  // ── Track start notification ──
  bool shouldNotifyTrackStarted = false;
  int? pendingTrackId;
  bool isHistoryNavigation = false;

  // ── Crossfade ──
  bool autoCrossfadeTriggered = false;
  bool crossfadeJustCompleted = false;
  Timer? crossfadeGraceTimer;
  // Флаг: следующий трек уже загружен в SoLoud (pre-load за ~30с до конца)
  bool nextTrackPreloaded = false;
  // Флаг: запущена фоновая загрузка следующего трека в кеш (для URL-треков)
  bool nextTrackDownloading = false;

  // ── Refresh timer ──
  Timer? refreshTracksTimer;

  // ── Silent freeze detection ──
  // Время начала тихого зависания (playing=false, не пауза пользователя)
  DateTime? silentFreezeStartTime;

  // ── Services ──
  CacheService? cacheService;
  ApiService? apiService;
  String? authCode;

  // ── Callbacks ──
  Function(int)? onTrackStarted;
  Function()? onTrackCompleted;
  Function()? onTrackChanged;
  Function()? onTrackSwitched;
  Function()? onMusicResumedAfterCommercial;
  Function()? onPlaylistChanged;
  Function()? onPlaylistReady;
  Function()? onCheckActivePlaylists;
  Function(int playlistId)? onGetOriginalPlaylist;
  Function(int trackId)? onRemoveTrackFromMegaPlaylist;
  // ScheduleService поддерживает дебаунсированное (2с) состояние сети,
  // специально сглаживающее флап интернета при восстановлении соединения —
  // см. _connectivitySubscription/_isOnline в schedule_service.dart. Когда
  // задан, оффлайн-проверки чёрного списка используют это состояние вместо
  // сырого Connectivity().checkConnectivity(), который может на секунду
  // отдать false-negative прямо в момент флапа (баг 79 — "интернет уже
  // восстановился, а кнопка ЧС всё ещё говорит, что его нет").
  bool Function()? getIsOnline;

  // ── Queue-driven selection (migration branch) ──
  // Когда заданы, AudioService спрашивает «какой трек дальше/назад» у очереди
  // (PlaybackQueue в ScheduleService) вместо инкремента индекса по массиву.
  // Возвращают трек или null (нечего играть). onPeekNext — для предзагрузки
  // (следующий трек без коммита перехода).
  Future<Track?> Function()? onRequestNextTrack;
  Track? Function()? onRequestPreviousTrack;
  Track? Function()? onPeekNextTrack;

  AudioServiceState(this.audioPlayer);
}
