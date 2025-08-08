import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../constants/colors.dart';
import '../../models/playlist.dart';
import 'dart:io';

class TrackCover extends StatelessWidget {
  final Track? track;
  final double size;

  const TrackCover({super.key, required this.track, this.size = 280});

  @override
  Widget build(BuildContext context) {
    if (track != null) {
      print('[TrackCover] Track: \\${track!.title}');
      print('[TrackCover] localCoverPath: \\${track!.localCoverPath}');
      print('[TrackCover] coverUrl: \\${track!.coverUrl}');
    }

    return Center(
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
              color: AppColors.accent.withAlpha((0.3 * 255).toInt()),
              blurRadius: 20,
              offset: const Offset(0, 10),
            ),
          ],
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child:
              track?.localCoverPath != null && track!.localCoverPath!.isNotEmpty
              ? Image.file(
                  File(track!.localCoverPath!),
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) {
                    print('[TrackCover] Error loading local cover: $error');
                    return _fallbackCover();
                  },
                )
              : track?.coverUrl != null
              ? CachedNetworkImage(
                  imageUrl: track!.coverUrl!,
                  fit: BoxFit.cover,
                  placeholder: (context, url) => _fallbackCover(),
                  errorWidget: (context, url, error) {
                    print('[TrackCover] Error loading network cover: $error');
                    return _fallbackCover();
                  },
                )
              : _fallbackCover(),
        ),
      ),
    );
  }

  Widget _fallbackCover() {
    return Container(
      color: AppColors.surface,
      child: const Icon(
        Icons.music_note,
        size: 80,
        color: AppColors.textSecondary,
      ),
    );
  }
}
