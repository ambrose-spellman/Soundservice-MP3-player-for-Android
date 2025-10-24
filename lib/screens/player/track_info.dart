import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../models/playlist.dart';
import '../../models/cached_track.dart';
import '../../services/cache_service.dart';
import '../../constants/colors.dart';
import 'dart:io';

class TrackInfo extends StatefulWidget {
  final Track? track;
  final double coverSize;

  const TrackInfo({super.key, required this.track, this.coverSize = 280});

  @override
  State<TrackInfo> createState() => _TrackInfoState();
}

class _TrackInfoState extends State<TrackInfo> {
  CachedTrack? _cachedTrack;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadCachedTrack();
  }

  @override
  void didUpdateWidget(TrackInfo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track?.id != widget.track?.id) {
      debugPrint(
        '[TrackInfo] Track changed from ${oldWidget.track?.id} to ${widget.track?.id}',
      );
      _loadCachedTrack();
    }
  }

  Future<void> _loadCachedTrack() async {
    if (widget.track == null) {
      setState(() {
        _cachedTrack = null;
        _isLoading = false;
      });
      return;
    }

    setState(() {
      _isLoading = true;
    });

    try {
      final cacheService = CacheService();
      debugPrint(
        '[TrackInfo] Loading cached track for ID: ${widget.track!.id}',
      );
      final cachedTrack = await cacheService.loadCachedTrack(widget.track!.id);
      debugPrint('[TrackInfo] Loaded cached track: ${cachedTrack?.title}');
      debugPrint(
        '[TrackInfo] Cached track cover path: ${cachedTrack?.coverPath}',
      );

      if (mounted) {
        setState(() {
          _cachedTrack = cachedTrack;
          _isLoading = false;
        });
      }
    } catch (e) {
      debugPrint('[TrackInfo] Error loading cached track: $e');
      if (mounted) {
        setState(() {
          _cachedTrack = null;
          _isLoading = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.track == null) {
      return const SizedBox.shrink();
    }

    return Column(
      children: [
        // Обложка трека
        Container(
          width: widget.coverSize,
          height: widget.coverSize,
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
            child: _buildCoverWidget(),
          ),
        ),
        const SizedBox(height: 24),
        // Информация о треке
        Text(
          widget.track!.title,
          style: Theme.of(context).textTheme.headlineMedium,
          textAlign: TextAlign.center,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        Text(
          widget.track!.artist,
          style: Theme.of(context).textTheme.bodyMedium,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
  }

  Widget _buildCoverWidget() {
    if (_isLoading) {
      return _loadingPlaceholder();
    }

    // Приоритет: кешированная обложка -> localCoverPath -> coverUrl
    if (_cachedTrack?.coverPath != null) {
      return _buildCoverImage(_cachedTrack!.coverPath!);
    } else if (widget.track?.localCoverPath != null &&
        widget.track!.localCoverPath!.isNotEmpty) {
      return _buildCoverImage(widget.track!.localCoverPath!);
    } else if (widget.track?.coverUrl != null) {
      return CachedNetworkImage(
        imageUrl: widget.track!.coverUrl!,
        fit: BoxFit.cover,
        placeholder: (context, url) => _loadingPlaceholder(),
        errorWidget: (context, url, error) {
          print('[TrackInfo] Error loading network cover: $error');
          return _fallbackCover();
        },
      );
    } else {
      return _fallbackCover();
    }
  }

  Widget _buildCoverImage(String path) {
    // Проверяем, является ли путь assets
    if (path.startsWith('assets/')) {
      return Image.asset(
        path,
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) {
          print('[TrackInfo] Error loading asset cover: $error');
          return _fallbackCover();
        },
      );
    } else {
      // Локальный файл
      return Image.file(
        File(path),
        fit: BoxFit.cover,
        errorBuilder: (context, error, stackTrace) {
          print('[TrackInfo] Error loading local cover: $error');
          return _fallbackCover();
        },
      );
    }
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

  Widget _loadingPlaceholder() {
    return Container(
      color: AppColors.surface,
      child: const Center(
        child: CircularProgressIndicator(
          valueColor: AlwaysStoppedAnimation<Color>(AppColors.accent),
          strokeWidth: 2,
        ),
      ),
    );
  }
}
