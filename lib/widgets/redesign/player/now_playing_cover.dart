import 'dart:io';
import 'package:flutter/material.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../../models/playlist.dart';
import '../../../models/cached_track.dart';
import '../../../services/cache_service.dart' hide debugPrint;
import '../../../theme/redesign_tokens.dart';

/// Обложка + название/автор трека (Figma node 1:1565 "cover+name").
///
/// Логика приоритета обложки (кеш -> localCoverPath -> coverUrl -> заглушка)
/// повторяет `TrackInfo` (lib/screens/player/track_info.dart), т.к. тот виджет
/// завязан на старый визуал (тень, radius 20, contain-фит) и используется
/// мобильным layout-ом — трогать его не стали, чтобы не задеть мобильную версию.
class NowPlayingCover extends StatefulWidget {
  const NowPlayingCover({
    super.key,
    required this.track,
    this.playlistName,
    this.isSwitching = false,
    this.size = defaultSize,
  });

  // 180 вместо 220 из Figma — компенсирует высоту стандартного Material
  // Slider (~48px под touch-таргет) и реальную высоту строк текста (шрифт
  // Manrope выше, чем закладывалось на глаз) в бюджете десктоп-панели,
  // чтобы всё помещалось без скролла. На телефоне места по вертикали
  // больше — NowPlayingCard передаёт размер побольше.
  static const double defaultSize = 180;

  final Track? track;
  final String? playlistName;
  final bool isSwitching;
  final double size;

  @override
  State<NowPlayingCover> createState() => _NowPlayingCoverState();
}

class _NowPlayingCoverState extends State<NowPlayingCover> {
  CachedTrack? _cachedTrack;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadCachedTrack();
  }

  @override
  void didUpdateWidget(NowPlayingCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track?.id != widget.track?.id) {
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
    setState(() => _isLoading = true);
    try {
      final cachedTrack = await CacheService().loadCachedTrack(
        widget.track!.id,
      );
      if (!mounted) return;
      setState(() {
        _cachedTrack = cachedTrack;
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _cachedTrack = null;
        _isLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.isSwitching) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _coverShell(const _CoverLoading()),
          const SizedBox(height: RSpacing.lg),
          const Text('Загрузка плейлиста...', style: RText.trackTitle),
        ],
      );
    }

    if (widget.track == null) return const SizedBox.shrink();

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _coverShell(_buildCoverContent()),
        const SizedBox(height: RSpacing.md),
        Text(
          widget.track!.title,
          style: RText.trackTitle,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 2),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                widget.track!.artist,
                style: RText.trackSubtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (widget.playlistName != null &&
                widget.playlistName!.isNotEmpty) ...[
              const Text(' · ', style: RText.trackSubtitle),
              Flexible(
                child: Text(
                  widget.playlistName!,
                  style: RText.trackSubtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _coverShell(Widget child) {
    return Container(
      width: widget.size,
      height: widget.size,
      decoration: BoxDecoration(
        color: RColors.border,
        borderRadius: RRadius.xlBr,
      ),
      child: ClipRRect(borderRadius: RRadius.xlBr, child: child),
    );
  }

  Widget _buildCoverContent() {
    if (_isLoading) return const _CoverLoading();

    // Приоритет: кешированная обложка -> localCoverPath -> coverUrl.
    if (_cachedTrack?.coverPath != null) {
      return _coverImage(_cachedTrack!.coverPath!);
    } else if (widget.track?.localCoverPath != null &&
        widget.track!.localCoverPath!.isNotEmpty) {
      return _coverImage(widget.track!.localCoverPath!);
    } else if (widget.track?.coverUrl != null) {
      return CachedNetworkImage(
        imageUrl: widget.track!.coverUrl!,
        fit: BoxFit.cover,
        placeholder: (context, url) => const _CoverLoading(),
        errorWidget: (context, url, error) => const _CoverFallback(),
      );
    }
    return const _CoverFallback();
  }

  Widget _coverImage(String path) {
    final image = path.startsWith('assets/')
        ? Image.asset(
            path,
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                const _CoverFallback(),
          )
        : Image.file(
            File(path),
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                const _CoverFallback(),
          );
    return image;
  }
}

class _CoverLoading extends StatelessWidget {
  const _CoverLoading();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: SizedBox(
        width: 24,
        height: 24,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          valueColor: AlwaysStoppedAnimation<Color>(RColors.accent),
        ),
      ),
    );
  }
}

class _CoverFallback extends StatelessWidget {
  const _CoverFallback();

  @override
  Widget build(BuildContext context) {
    return const Center(
      child: Icon(Icons.music_note, size: 64, color: RColors.textTertiary),
    );
  }
}
