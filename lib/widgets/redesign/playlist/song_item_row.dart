import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../../../models/cached_track.dart';
import '../../../models/playlist.dart';
import '../../../services/cache_service.dart' hide debugPrint;
import '../../../theme/redesign_tokens.dart';

/// Строка трека в списке "Песни" попапа плейлиста (Figma node 1:1866) —
/// только обложка и информация, без кнопок справа (play/pause и статус
/// скачивания убраны по просьбе — трек в списке ничего не делает по тапу).
class SongItemRow extends StatefulWidget {
  const SongItemRow({
    super.key,
    required this.track,
    required this.playlistName,
  });

  final Track track;
  final String playlistName;

  @override
  State<SongItemRow> createState() => _SongItemRowState();
}

class _SongItemRowState extends State<SongItemRow> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: Container(
        decoration: BoxDecoration(
          color: _hovering ? RColors.rowHoverBg : Colors.transparent,
          borderRadius: RRadius.lgBr,
        ),
        padding: const EdgeInsets.all(RSpacing.sm),
        child: Row(
          children: [
            _SongCover(track: widget.track),
            const SizedBox(width: RSpacing.lg),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.track.title,
                    style: RText.trackTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(
                        child: Text(
                          widget.track.artist,
                          style: RText.trackSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Text(' · ', style: RText.trackSubtitle),
                      Flexible(
                        child: Text(
                          widget.playlistName,
                          style: RText.trackSubtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SongCover extends StatefulWidget {
  const _SongCover({required this.track});

  final Track track;

  @override
  State<_SongCover> createState() => _SongCoverState();
}

class _SongCoverState extends State<_SongCover> {
  CachedTrack? _cachedTrack;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_SongCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.id != widget.track.id) _load();
  }

  Future<void> _load() async {
    setState(() => _isLoading = true);
    try {
      final cached = await CacheService().loadCachedTrack(widget.track.id);
      if (!mounted) return;
      setState(() {
        _cachedTrack = cached;
        _isLoading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _isLoading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        color: RColors.border,
        borderRadius: RRadius.mdBr,
      ),
      child: ClipRRect(borderRadius: RRadius.mdBr, child: _content()),
    );
  }

  Widget _content() {
    if (_isLoading) return const SizedBox.shrink();

    final coverPath = _cachedTrack?.coverPath ?? widget.track.localCoverPath;
    if (coverPath != null && coverPath.isNotEmpty) {
      return coverPath.startsWith('assets/')
          ? Image.asset(
              coverPath,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const _CoverFallback(),
            )
          : Image.file(
              File(coverPath),
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => const _CoverFallback(),
            );
    }
    if (widget.track.coverUrl != null) {
      return CachedNetworkImage(
        imageUrl: widget.track.coverUrl!,
        fit: BoxFit.cover,
        placeholder: (_, _) => const SizedBox.shrink(),
        errorWidget: (_, _, _) => const _CoverFallback(),
      );
    }
    return const _CoverFallback();
  }
}

class _CoverFallback extends StatelessWidget {
  const _CoverFallback();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Opacity(
        opacity: 0.48,
        child: SizedBox(
          width: 16,
          height: 16,
          child: SvgPicture.asset(
            'assets/icon/music.svg',
            colorFilter: const ColorFilter.mode(
              RColors.textPrimary,
              BlendMode.srcIn,
            ),
          ),
        ),
      ),
    );
  }
}
