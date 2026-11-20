import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:just_audio/just_audio.dart' as ja;
import 'package:provider/provider.dart';
import '../../../models/cached_track.dart';
import '../../../models/playlist.dart';
import '../../../providers/app_provider.dart';
import '../../../services/audio_service.dart';
import '../../../services/cache_service.dart' hide debugPrint;
import '../../../theme/redesign_tokens.dart';
import '../blacklist_toast.dart';

/// Строка трека в списке "Песни" попапа плейлиста (Figma node 1:1866) —
/// справа кнопка play/pause для текущего играющего трека (жёлтая, Figma
/// instance 1:522) или добавления в чёрный список для остальных (Figma
/// node 1:1877).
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
            const SizedBox(width: RSpacing.lg),
            _TrailingButton(track: widget.track),
          ],
        ),
      ),
    );
  }
}

class _TrailingButton extends StatelessWidget {
  const _TrailingButton({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    return Consumer<AppProvider>(
      builder: (context, provider, child) {
        final audioService = provider.scheduleService.audioService;
        return StreamBuilder<Track?>(
          stream: audioService.currentTrackStream,
          initialData: audioService.currentTrack,
          builder: (context, snapshot) {
            final isCurrentTrack = snapshot.data?.id == track.id;
            return isCurrentTrack
                ? _PlayPauseMiniButton(audioService: audioService)
                : _BlacklistMiniButton(provider: provider, track: track);
          },
        );
      },
    );
  }
}

/// Play/pause для строки текущего играющего трека (Figma instance 1:522 —
/// жёлтая кнопка с иконкой паузы вместо иконки ЧС).
class _PlayPauseMiniButton extends StatefulWidget {
  const _PlayPauseMiniButton({required this.audioService});

  final AudioPlayerService audioService;

  @override
  State<_PlayPauseMiniButton> createState() => _PlayPauseMiniButtonState();
}

class _PlayPauseMiniButtonState extends State<_PlayPauseMiniButton> {
  @override
  Widget build(BuildContext context) {
    return StreamBuilder<ja.PlayerState>(
      stream: widget.audioService.playerStateStream.cast<ja.PlayerState>(),
      initialData: widget.audioService.playerState as ja.PlayerState?,
      builder: (context, snapshot) {
        final isPlaying =
            (snapshot.data ?? widget.audioService.playerState as ja.PlayerState)
                .playing;
        return Material(
          color: RColors.accent,
          borderRadius: RRadius.mdBr,
          child: InkWell(
            focusColor: RColors.accentPressed,
            borderRadius: RRadius.mdBr,
            onTap: isPlaying
                ? () => widget.audioService.pause()
                : () => widget.audioService.play(),
            child: SizedBox(
              width: 48,
              height: 48,
              child: Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: SvgPicture.asset(
                    isPlaying
                        ? 'assets/icon/player_pause.svg'
                        : 'assets/icon/play.svg',
                    colorFilter: const ColorFilter.mode(
                      RColors.textOnAccent,
                      BlendMode.srcIn,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Добавление конкретного трека строки в чёрный список (Figma node
/// 1:1877). В отличие от кнопки в плеере, работает не только с текущим
/// играющим треком — AudioPlayerService.addTrackToBlacklist() сам решает,
/// нужен ли кроссфейд (если это всё же текущий трек) или просто банит трек
/// на сервере и убирает из мега-плейлиста без прерывания воспроизведения.
class _BlacklistMiniButton extends StatefulWidget {
  const _BlacklistMiniButton({required this.provider, required this.track});

  final AppProvider provider;
  final Track track;

  @override
  State<_BlacklistMiniButton> createState() => _BlacklistMiniButtonState();
}

class _BlacklistMiniButtonState extends State<_BlacklistMiniButton> {
  // ВАЖНО: см. аналогичный флаг в NowPlayingCard — синхронная локальная
  // блокировка, не зависящая от того, успел ли Consumer перестроить дерево
  // между тапом и ответом сервера (баг: экран "схлопывался" после
  // нескольких быстрых нажатий на ЧС подряд).
  bool _isProcessing = false;

  Future<void> _handleTap(BuildContext context) async {
    if (_isProcessing) return;
    setState(() => _isProcessing = true);
    try {
      final success = await widget.provider.addTrackToBlacklist(
        widget.track.id,
      );
      if (!success && widget.provider.blacklistError != null) {
        if (context.mounted) {
          BlacklistToast.show(context, widget.provider.blacklistError!);
        }
        widget.provider.clearBlacklistError();
      }
    } finally {
      if (mounted) setState(() => _isProcessing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isBusy = widget.provider.isAddingToBlacklist || _isProcessing;
    final canTap = widget.provider.canAddToBlacklist && !isBusy;
    return Material(
      color: RColors.border,
      borderRadius: RRadius.mdBr,
      child: InkWell(
        focusColor: RColors.focusOverlay,
        borderRadius: RRadius.mdBr,
        onTap: canTap ? () => _handleTap(context) : null,
        child: SizedBox(
          width: 48,
          height: 48,
          child: Tooltip(
            message: isBusy
                ? 'Добавление в черный список...'
                : widget.provider.blacklistLimitTooltip,
            child: Center(
              child: isBusy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: RColors.textSecondary,
                      ),
                    )
                  : SizedBox(
                      width: 16,
                      height: 16,
                      child: SvgPicture.asset(
                        'assets/icon/player_blacklist.svg',
                        colorFilter: ColorFilter.mode(
                          canTap ? RColors.textPrimary : RColors.textTertiary,
                          BlendMode.srcIn,
                        ),
                      ),
                    ),
            ),
          ),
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
