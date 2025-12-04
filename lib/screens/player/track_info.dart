import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:just_audio/just_audio.dart';
import '../../models/playlist.dart';
import '../../models/cached_track.dart';
import '../../services/cache_service.dart' hide debugPrint;
import '../../constants/colors.dart';
import 'dart:io';

class TrackInfo extends StatefulWidget {
  final Track? track;
  final double coverSize;
  final bool isPlayingCommercial;
  final String? playlistName;
  final ProcessingState? processingState;
  final bool isTrackReady;

  const TrackInfo({
    super.key,
    required this.track,
    this.coverSize = 280,
    this.isPlayingCommercial = false,
    this.playlistName,
    this.processingState,
    this.isTrackReady = true,
  });

  @override
  State<TrackInfo> createState() => _TrackInfoState();
}

class _TrackInfoState extends State<TrackInfo> with TickerProviderStateMixin {
  CachedTrack? _cachedTrack;
  bool _isLoading = true;
  late AnimationController _fadeController;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _fadeController = AnimationController(
      duration: const Duration(milliseconds: 500),
      vsync: this,
    );
    _fadeAnimation = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _fadeController, curve: Curves.easeInOut),
    );
    _loadCachedTrack();
  }

  @override
  void didUpdateWidget(TrackInfo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track?.id != widget.track?.id) {
      debugPrint(
        '[TrackInfo] Track changed from ${oldWidget.track?.id} to ${widget.track?.id}',
      );
      // Плавно скрываем старую обложку перед загрузкой новой
      _fadeController.reverse().then((_) {
        _loadCachedTrack();
      });
    }
  }

  @override
  void dispose() {
    _fadeController.dispose();
    super.dispose();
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
        // Плавно показываем новую обложку
        _fadeController.forward();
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
        // Зарезервированное место для индикатора рекламы
        SizedBox(
          height: 52, // Увеличенная высота для рекламы
          child: widget.isPlayingCommercial
              ? Container(
                  margin: const EdgeInsets.only(bottom: 10),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.orange, width: 1),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.campaign, color: Colors.orange, size: 18),
                      const SizedBox(width: 8),
                      Text(
                        'Реклама',
                        style: TextStyle(
                          color: Colors.orange,
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                )
              : const SizedBox.shrink(), // Пустое место когда реклама не играет
        ),
        // Обложка трека с анимацией
        AnimatedBuilder(
          animation: _fadeAnimation,
          builder: (context, child) {
            return Transform.scale(
              scale: 0.8 + (0.2 * _fadeAnimation.value),
              child: Opacity(
                opacity: _fadeAnimation.value,
                child: Container(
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
                    clipBehavior: Clip.antiAlias, // Улучшенное сглаживание краев
                    child: Stack(
                      children: [
                        // Используем SizedBox для ограничения размера, чтобы изображение не обрезалось
                        SizedBox(
                          width: widget.coverSize,
                          height: widget.coverSize,
                          child: _buildCoverWidget(),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 24),
        // Информация о треке без лоадера/скелетона
        AnimatedBuilder(
          animation: _fadeAnimation,
          builder: (context, child) {
            return Opacity(
              opacity: _fadeAnimation.value,
              child: Column(
                children: [
                  if (widget.playlistName != null &&
                      widget.playlistName!.isNotEmpty) ...[
                    Text(
                      widget.playlistName!,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: AppColors.textSecondary,
                      ),
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 6),
                  ],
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
              ),
            );
          },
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
        fit: BoxFit.contain, // Изменено с cover на contain, чтобы изображение не обрезалось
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
        fit: BoxFit.contain, // Изменено с cover на contain, чтобы изображение не обрезалось
        errorBuilder: (context, error, stackTrace) {
          print('[TrackInfo] Error loading asset cover: $error');
          return _fallbackCover();
        },
      );
    } else {
      // Локальный файл
      return Image.file(
        File(path),
        fit: BoxFit.contain, // Изменено с cover на contain, чтобы изображение не обрезалось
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
