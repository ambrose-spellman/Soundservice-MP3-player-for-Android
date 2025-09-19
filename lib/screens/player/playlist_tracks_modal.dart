import 'package:flutter/material.dart';
import '../../models/playlist.dart';
import '../../constants/colors.dart';

class PlaylistTracksModal extends StatelessWidget {
  final Playlist playlist;
  final Track? currentTrack;

  const PlaylistTracksModal({
    super.key,
    required this.playlist,
    required this.currentTrack,
  });

  @override
  Widget build(BuildContext context) {
    final screenHeight = MediaQuery.of(context).size.height;
    final maxHeight = screenHeight * 0.7; // Максимум 70% высоты экрана

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Заголовок с кнопкой закрытия
          Container(
            padding: const EdgeInsets.all(16.0),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: AppColors.textSecondary.withValues(alpha: 0.1),
                  width: 1,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(Icons.playlist_play, color: AppColors.accent, size: 24),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    playlist.name,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      color: AppColors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.of(context).pop(),
                  icon: Icon(Icons.close, color: AppColors.textSecondary),
                ),
              ],
            ),
          ),

          // Список треков с прокруткой
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              itemCount: playlist.tracks.length,
              itemBuilder: (context, index) {
                final track = playlist.tracks[index];
                final isActive =
                    currentTrack != null && track.id == currentTrack!.id;
                return Container(
                  color: isActive
                      ? AppColors.accent.withValues(alpha: 0.1)
                      : Colors.transparent,
                  child: ListTile(
                    leading: Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: isActive ? AppColors.accent : AppColors.surface,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(
                        isActive ? Icons.equalizer : Icons.music_note,
                        color: isActive
                            ? Colors.white
                            : AppColors.textSecondary,
                        size: 20,
                      ),
                    ),
                    title: Text(
                      track.title,
                      style: TextStyle(
                        color: isActive
                            ? AppColors.accent
                            : AppColors.textPrimary,
                        fontWeight: isActive
                            ? FontWeight.w600
                            : FontWeight.normal,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      track.artist,
                      style: TextStyle(color: AppColors.textSecondary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: isActive
                        ? Icon(Icons.play_arrow, color: AppColors.accent)
                        : null,
                    onTap: () {
                      // Здесь можно добавить логику для переключения на трек
                      Navigator.of(context).pop();
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
