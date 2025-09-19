import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import '../../services/audio_service.dart';
import '../../providers/app_provider.dart';

class CurrentTrackInfo extends StatelessWidget {
  final AudioPlayerService audioService;

  const CurrentTrackInfo({super.key, required this.audioService});

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        return StreamBuilder<Track>(
          stream: audioService.currentTrackStream,
          builder: (context, snapshot) {
            final track = snapshot.data;
            final currentPlaylist = provider.currentPlaylist;

            // Проверяем готовность плейлиста
            final isPlaylistReady =
                currentPlaylist != null &&
                provider.scheduleService.isPlaylistReadyToPlay(
                  currentPlaylist.id,
                );

            // Если плейлист готов, показываем информацию о треке (даже если track == null)
            if (isPlaylistReady) {
              // Если есть трек, показываем его информацию
              if (track != null) {
                return _buildTrackInfo(context, track);
              } else {
                // Если трека нет, но плейлист готов, показываем информацию о первом треке
                return _buildFirstTrackInfo(context, currentPlaylist!);
              }
            } else {
              // Показываем скелетон если плейлист не готов
              return _buildSkeleton(context);
            }
          },
        );
      },
    );
  }

  Widget _buildFirstTrackInfo(BuildContext context, Playlist playlist) {
    // Берем первый трек из плейлиста для отображения
    final firstTrack = playlist.tracks.isNotEmpty
        ? playlist.tracks.first
        : null;

    if (firstTrack == null) {
      return _buildSkeleton(context);
    }

    return Container(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          // Статичный плейсхолдер для обложки трека
          Container(
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  AppColors.surface,
                  AppColors.surface.withValues(alpha: 0.8),
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.3),
                  blurRadius: 20,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                children: [
                  // Фоновый градиент
                  Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          AppColors.accent.withValues(alpha: 0.1),
                          AppColors.accent.withValues(alpha: 0.05),
                        ],
                      ),
                    ),
                  ),
                  // Иконка музыки
                  Center(
                    child: Icon(
                      Icons.music_note,
                      size: 80,
                      color: AppColors.accent.withValues(alpha: 0.6),
                    ),
                  ),
                  // Опциональная обложка поверх плейсхолдера (если есть)
                  if (firstTrack.coverUrl != null &&
                      firstTrack.coverUrl!.isNotEmpty)
                    Image.network(
                      firstTrack.coverUrl!,
                      fit: BoxFit.cover,
                      width: 200,
                      height: 200,
                      errorBuilder: (context, error, stackTrace) {
                        // Если ошибка загрузки, показываем только плейсхолдер
                        return const SizedBox.shrink();
                      },
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // Название трека
          Text(
            firstTrack.title,
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),

          // Исполнитель
          Text(
            firstTrack.artist,
            style: Theme.of(
              context,
            ).textTheme.bodyLarge?.copyWith(color: AppColors.textSecondary),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),

          const SizedBox(height: 8),

          // Индикатор готовности
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            decoration: BoxDecoration(
              color: AppColors.accent.withValues(alpha: 0.2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.check_circle, color: AppColors.accent, size: 16),
                const SizedBox(width: 4),
                Text(
                  'Готов к воспроизведению',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: AppColors.accent,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSkeleton(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          // Скелетон обложки
          Container(
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  AppColors.surface,
                  AppColors.surface.withValues(alpha: 0.8),
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.3),
                  blurRadius: 20,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                children: [
                  // Фоновый градиент
                  Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          AppColors.accent.withValues(alpha: 0.1),
                          AppColors.accent.withValues(alpha: 0.05),
                        ],
                      ),
                    ),
                  ),
                  // Иконка музыки
                  Center(
                    child: Icon(
                      Icons.music_note,
                      size: 80,
                      color: AppColors.accent.withValues(alpha: 0.6),
                    ),
                  ),
                  // Анимация загрузки
                  Center(
                    child: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: AppColors.accent.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: const Center(
                        child: SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(
                              AppColors.accent,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // Скелетон названия трека
          Container(
            width: 180,
            height: 24,
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          const SizedBox(height: 8),

          // Скелетон исполнителя
          Container(
            width: 120,
            height: 16,
            decoration: BoxDecoration(
              color: AppColors.surface,
              borderRadius: BorderRadius.circular(8),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTrackInfo(BuildContext context, Track track) {
    return Container(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          // Статичный плейсхолдер для обложки трека
          Container(
            width: 200,
            height: 200,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  AppColors.surface,
                  AppColors.surface.withValues(alpha: 0.8),
                ],
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.3),
                  blurRadius: 20,
                  offset: const Offset(0, 10),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                children: [
                  // Фоновый градиент
                  Container(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          AppColors.accent.withValues(alpha: 0.1),
                          AppColors.accent.withValues(alpha: 0.05),
                        ],
                      ),
                    ),
                  ),
                  // Иконка музыки
                  Center(
                    child: Icon(
                      Icons.music_note,
                      size: 80,
                      color: AppColors.accent.withValues(alpha: 0.6),
                    ),
                  ),
                  // Опциональная обложка поверх плейсхолдера (если есть)
                  if (track.coverUrl != null && track.coverUrl!.isNotEmpty)
                    Image.network(
                      track.coverUrl!,
                      fit: BoxFit.cover,
                      width: 200,
                      height: 200,
                      errorBuilder: (context, error, stackTrace) {
                        // Если ошибка загрузки, показываем только плейсхолдер
                        return const SizedBox.shrink();
                      },
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 20),

          // Название трека
          Text(
            track.title,
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
            ),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 8),

          // Исполнитель
          Text(
            track.artist,
            style: Theme.of(
              context,
            ).textTheme.bodyLarge?.copyWith(color: AppColors.textSecondary),
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
