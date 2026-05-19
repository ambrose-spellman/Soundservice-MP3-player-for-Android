/// Экраны приложения — единый enum вместо 15+ boolean-флагов
enum AppScreen {
  splash,   // Брендинг (1.5с), всегда показывается первым
  auth,     // Ввод кода (если нет сохранённого или код невалиден)
  player,   // Основной плеер (показывает PlaylistDownloadingWidget при isLoadingFirstTracks=true)
}

/// Этапы загрузки при старте — отображается через PlaylistDownloadingWidget внутри плеера
enum LoadingStage {
  none, // Нет загрузки
  checkingPlaylists, // "Смотрим какие плейлисты активны"
  downloadingTracks, // "Скачиваем первые песни" с прогресс-баром
  mixingTracks, // "Смешиваем треки"
  ready, // Готово, показываем плеер
}
