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
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.all(16.0),
          child: Text(
            'Треки плейлиста',
            style: Theme.of(context).textTheme.titleLarge,
          ),
        ),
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
                    ? AppColors.accent.withAlpha((0.2 * 255).toInt())
                    : Colors.transparent,
                child: ListTile(
                  leading: isActive
                      ? const Icon(Icons.play_arrow, color: AppColors.accent)
                      : const Icon(
                          Icons.music_note,
                          color: AppColors.textSecondary,
                        ),
                  title: Text(
                    track.title,
                    style: TextStyle(
                      color: isActive
                          ? AppColors.accent
                          : AppColors.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    track.artist,
                    style: TextStyle(
                      color: isActive
                          ? AppColors.accent
                          : AppColors.textSecondary,
                    ),
                  ),
                ),
              );
            },
          ),
        ),
        const SizedBox(height: 16),
      ],
    );
  }
}
